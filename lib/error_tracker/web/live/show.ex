defmodule ErrorTracker.Web.Live.Show do
  @moduledoc false
  use ErrorTracker.Web, :live_view

  import Ecto.Query

  alias ErrorTracker.Error
  alias ErrorTracker.Occurrence
  alias ErrorTracker.Repo
  alias ErrorTracker.Web.Search

  @occurrences_to_navigate 50

  # GitHub refuses new-issue URLs much longer than this.
  @github_url_limit 8_000
  @truncated "\n(truncated: use Copy error for the full details)"

  @impl Phoenix.LiveView
  def mount(%{"id" => id} = params, _session, socket) do
    error = Repo.get!(Error, id)

    {:ok,
     assign(socket,
       error: error,
       app: Application.fetch_env!(:error_tracker, :otp_app),
       search: Search.from_params(params)
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(params, uri, socket) do
    occurrence =
      if occurrence_id = params["occurrence_id"] do
        socket.assigns.error
        |> Ecto.assoc(:occurrences)
        |> Repo.get!(occurrence_id)
      else
        socket.assigns.error
        |> Ecto.assoc(:occurrences)
        |> order_by([o], desc: o.id)
        |> limit(1)
        |> Repo.one()
      end

    copy_error_text = copy_error_text(socket.assigns.error, occurrence, socket.assigns.app)

    github_issue_url =
      if repo = Application.get_env(:error_tracker, :github_repo) do
        error_url = uri |> URI.merge(occurrence_path(socket, occurrence)) |> URI.to_string()
        github_issue_url(repo, socket.assigns.error, error_url, copy_error_text)
      end

    socket =
      socket
      |> assign(occurrence: occurrence)
      |> assign(copy_error_text: copy_error_text, github_issue_url: github_issue_url)
      |> load_related_occurrences()

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("occurrence_navigation", %{"occurrence_id" => id}, socket) do
    occurrence_path =
      occurrence_path(
        socket,
        %Occurrence{error_id: socket.assigns.error.id, id: id},
        socket.assigns.search
      )

    {:noreply, push_patch(socket, to: occurrence_path)}
  end

  @impl Phoenix.LiveView
  def handle_event("resolve", _params, socket) do
    {:ok, updated_error} = ErrorTracker.resolve(socket.assigns.error)

    {:noreply, assign(socket, :error, updated_error)}
  end

  @impl Phoenix.LiveView
  def handle_event("unresolve", _params, socket) do
    {:ok, updated_error} = ErrorTracker.unresolve(socket.assigns.error)

    {:noreply, assign(socket, :error, updated_error)}
  end

  @impl Phoenix.LiveView
  def handle_event("mute", _params, socket) do
    {:ok, updated_error} = ErrorTracker.mute(socket.assigns.error)

    {:noreply, assign(socket, :error, updated_error)}
  end

  @impl Phoenix.LiveView
  def handle_event("unmute", _params, socket) do
    {:ok, updated_error} = ErrorTracker.unmute(socket.assigns.error)

    {:noreply, assign(socket, :error, updated_error)}
  end

  defp load_related_occurrences(socket) do
    current_occurrence = socket.assigns.occurrence
    base_query = Ecto.assoc(socket.assigns.error, :occurrences)

    half_limit = floor(@occurrences_to_navigate / 2)

    previous_occurrences_query = where(base_query, [o], o.id < ^current_occurrence.id)
    next_occurrences_query = where(base_query, [o], o.id > ^current_occurrence.id)
    previous_count = Repo.aggregate(previous_occurrences_query, :count)
    next_count = Repo.aggregate(next_occurrences_query, :count)

    {previous_limit, next_limit} =
      cond do
        previous_count < half_limit and next_count < half_limit ->
          {previous_count, next_count}

        previous_count < half_limit ->
          {previous_count, @occurrences_to_navigate - previous_count - 1}

        next_count < half_limit ->
          {@occurrences_to_navigate - next_count - 1, next_count}

        true ->
          {half_limit, half_limit}
      end

    occurrences =
      [
        related_occurrences(next_occurrences_query, next_limit),
        current_occurrence,
        related_occurrences(previous_occurrences_query, previous_limit)
      ]
      |> List.flatten()
      |> Enum.reverse()

    total_occurrences =
      socket.assigns.error
      |> Ecto.assoc(:occurrences)
      |> Repo.aggregate(:count)

    next_occurrence =
      base_query
      |> where([o], o.id > ^current_occurrence.id)
      |> order_by([o], asc: o.id)
      |> limit(1)
      |> select([:id, :error_id, :inserted_at])
      |> Repo.one()

    prev_occurrence =
      base_query
      |> where([o], o.id < ^current_occurrence.id)
      |> order_by([o], desc: o.id)
      |> limit(1)
      |> select([:id, :error_id, :inserted_at])
      |> Repo.one()

    socket
    |> assign(:occurrences, occurrences)
    |> assign(:total_occurrences, total_occurrences)
    |> assign(:next, next_occurrence)
    |> assign(:prev, prev_occurrence)
  end

  defp related_occurrences(query, num_results) do
    query
    |> order_by([o], desc: o.id)
    |> select([:id, :error_id, :inserted_at])
    |> limit(^num_results)
    |> Repo.all()
  end

  @doc false
  def copy_error_text(%Error{} = error, %Occurrence{} = occurrence, app) do
    [
      "Error ##{error.id}",
      "Occurrence ##{occurrence.id}",
      "Kind: #{error.kind}",
      "Message:\n#{occurrence.reason}",
      source_section(error),
      breadcrumbs_section(occurrence.breadcrumbs),
      stacktrace_section(occurrence.stacktrace, app),
      context_section(occurrence.context)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp source_section(%Error{} = error) do
    if Error.has_source_info?(error) do
      String.trim("""
      Source:
      #{error.source_function}
      #{error.source_line}
      """)
    end
  end

  defp breadcrumbs_section([]), do: nil
  defp breadcrumbs_section(nil), do: nil

  defp breadcrumbs_section(breadcrumbs) do
    breadcrumbs =
      breadcrumbs
      |> Enum.reverse()
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {breadcrumb, index} -> "#{index}. #{breadcrumb}" end)

    "Breadcrumbs:\n#{breadcrumbs}"
  end

  defp stacktrace_section(%{lines: []}, _app), do: nil
  defp stacktrace_section(nil, _app), do: nil

  defp stacktrace_section(stacktrace, app) do
    lines =
      Enum.map_join(stacktrace.lines, "\n", fn line ->
        application = line.application || to_string(app)
        location = if line.line, do: "#{line.file}:#{line.line}", else: "(nofile)"

        "(#{application}) #{line.module}.#{line.function}/#{line.arity}\n    #{location}"
      end)

    "Stacktrace:\n#{lines}"
  end

  defp header_button_class do
    [
      "rounded-lg border border-gray-700 light:border-gray-300 px-3 py-2 text-sm font-semibold",
      "text-sky-500 light:text-sky-600 hover:bg-gray-300/10 light:hover:bg-gray-100"
    ]
  end

  @doc false
  def github_issue_url(repo, %Error{} = error, error_url, details) do
    base = "https://github.com/#{repo}/issues/new?" <> URI.encode_query(%{"title" => issue_title(error)})
    fence = fence(details)
    head = "#{error_url}\n\n#{fence}\n"
    tail = "\n#{fence}"
    budget = @github_url_limit - byte_size(base <> "&body=") - encoded_size(head) - encoded_size(tail)

    base <> "&body=" <> URI.encode_www_form(head <> fit(details, budget) <> tail)
  end

  defp issue_title(%Error{} = error) do
    [reason | _rest] = String.split(error.reason, "\n", parts: 2)
    String.slice("#{sanitize_module(error.kind)}: #{String.trim(reason)}", 0, 200)
  end

  # A Markdown fence longer than any run of backticks in the text.
  defp fence(text) do
    longest = ~r/`+/ |> Regex.scan(text) |> Enum.map(fn [run] -> byte_size(run) end) |> Enum.max(fn -> 0 end)
    String.duplicate("`", max(3, longest + 1))
  end

  defp fit(text, budget) do
    if encoded_size(text) <= budget do
      text
    else
      binary_part(text, 0, prefix_size(text, budget - encoded_size(@truncated), 0)) <> @truncated
    end
  end

  # Bytes of the longest run of whole graphemes that encodes within budget.
  defp prefix_size(text, budget, size) do
    with {grapheme, rest} <- String.next_grapheme(text),
         cost = encoded_size(grapheme),
         true <- cost <= budget do
      prefix_size(rest, budget - cost, size + byte_size(grapheme))
    else
      _end_or_over -> size
    end
  end

  defp encoded_size(text), do: text |> URI.encode_www_form() |> byte_size()

  defp context_section(context) do
    json =
      context
      |> ErrorTracker.__default_json_encoder__().encode_to_iodata!()
      |> IO.iodata_to_binary()

    "Context:\n#{json}"
  end
end
