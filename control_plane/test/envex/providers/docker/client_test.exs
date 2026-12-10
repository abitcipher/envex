defmodule Envex.Providers.Docker.ClientTest do
  use ExUnit.Case, async: true

  alias Envex.Providers.Docker.Client

  defp frame(stream, text), do: <<stream, 0, 0, 0, byte_size(text)::32, text::binary>>

  test "framed logs: stdout and stderr, several lines per frame, a cut stream" do
    bin =
      frame(1, "one\ntwo\n") <>
        frame(2, "oops\r\n") <> frame(1, "three\n") <> <<1, 0, 0, 0, 0, 0, 0, 9, "cut">>

    assert Client.demux(bin) == [
             {:stdout, "one"},
             {:stdout, "two"},
             {:stderr, "oops"},
             {:stdout, "three"},
             {:stdout, (<<1, 0, 0, 0, 0, 0, 0, 9>> <> "cut") |> String.replace_invalid()}
           ]
  end

  test "TTY logs are plain text; invalid bytes never break encoding" do
    assert Client.demux("a\nb\n") == [{:stdout, "a"}, {:stdout, "b"}]
    [{:stdout, line}] = Client.demux(<<"bad ", 0xFF, " byte\n">>)
    assert String.valid?(line)
    assert Jason.encode!(line) =~ "bad"
  end
end
