defmodule ErrorTracker.Web.Live.ShowTest do
  use ExUnit.Case, async: true

  alias ErrorTracker.Error
  alias ErrorTracker.Occurrence
  alias ErrorTracker.Stacktrace
  alias ErrorTracker.Web.Live.Show

  test "copy_error_text/3 includes LLM-friendly error details" do
    error = %Error{
      id: 123,
      kind: "Elixir.RuntimeError",
      source_function: "Demo.run/1",
      source_line: "lib/demo.ex:10"
    }

    occurrence = %Occurrence{
      id: 456,
      reason: "Something broke",
      breadcrumbs: ["opened dashboard", "clicked button"],
      context: %{"request_id" => "req-1"},
      stacktrace: %Stacktrace{
        lines: [
          %Stacktrace.Line{
            application: "demo",
            module: "Demo",
            function: "run",
            arity: 1,
            file: "lib/demo.ex",
            line: 10
          },
          %Stacktrace.Line{
            application: nil,
            module: "Kernel",
            function: "apply",
            arity: 2,
            file: "nofile",
            line: nil
          }
        ]
      }
    }

    text = Show.copy_error_text(error, occurrence, :fallback_app)

    assert text =~ "Error #123"
    assert text =~ "Occurrence #456"
    assert text =~ "Kind: Elixir.RuntimeError"
    assert text =~ "Message:\nSomething broke"
    assert text =~ "Source:\nDemo.run/1\nlib/demo.ex:10"
    assert text =~ "Breadcrumbs:\n1. clicked button\n2. opened dashboard"
    assert text =~ "(demo) Demo.run/1\n    lib/demo.ex:10"
    assert text =~ "(fallback_app) Kernel.apply/2\n    (nofile)"
    assert text =~ ~s("request_id":"req-1")
  end

  describe "github_issue_url/4" do
    @error %Error{id: 123, kind: "Elixir.RuntimeError", reason: "Something broke\nsecond line"}
    @error_url "https://example.com/errors/123/456"

    test "opens a new issue on the repo, titled after the error" do
      url = Show.github_issue_url("acme/app", @error, @error_url, "Error #123\n\nKind: x")

      assert %URI{scheme: "https", host: "github.com", path: "/acme/app/issues/new", query: query} =
               URI.parse(url)

      params = URI.decode_query(query)
      assert params["title"] == "RuntimeError: Something broke"
      assert params["body"] =~ @error_url
      assert params["body"] =~ "```\nError #123\n\nKind: x\n```"
    end

    test "fences the details past any backticks they contain" do
      url = Show.github_issue_url("acme/app", @error, @error_url, "a ```` b")

      %URI{query: query} = URI.parse(url)
      assert URI.decode_query(query)["body"] =~ "`````\na ```` b\n`````"
    end

    test "trims the details to keep the URL within GitHub's limit" do
      text = String.duplicate("é{\"k\": [1, 2]}\n", 2_000)

      url = Show.github_issue_url("acme/app", @error, @error_url, text)

      assert byte_size(url) <= 8_000
      %URI{query: query} = URI.parse(url)
      body = URI.decode_query(query)["body"]
      assert String.valid?(body)
      assert body =~ "é{\"k\": [1, 2]}"
      assert String.ends_with?(body, "(truncated: use Copy error for the full details)\n```")
    end
  end
end
