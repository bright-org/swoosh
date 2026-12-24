defmodule Swoosh.ApiClient do
  @moduledoc """
  Specification for a Swoosh API client.

  This fork implements the HTTP client directly in this module on top of
  Erlang's `:ssl` module (AtomVM's estdlib), because OTP's `:httpc` and the
  upstream clients (`Swoosh.ApiClient.Hackney`, `Swoosh.ApiClient.Finch`,
  `Swoosh.ApiClient.Req`) are not available on AtomVM. The client speaks
  HTTP/1.1 with `Connection: close` over TLS.
  """

  @type url :: binary()
  @type headers :: [{binary(), binary()}]
  @type body :: binary()
  @type status :: pos_integer()

  @doc """
  Callback to initializes the given api client.
  """
  @callback init() :: :ok

  @doc """
  Callback invoked when posting to a given URL.
  """
  @callback post(url, headers, body, Swoosh.Email.t()) ::
              {:ok, status, headers, body} | {:error, term()}

  @optional_callbacks init: 0

  @doc """
  API used by adapters to post to a given URL with headers, body, and email.
  """
  def post(url, headers, body, _email) do
    url = IO.iodata_to_binary(url)

    with :ok <- :ssl.start(),
         {:ok, {host, port, path}} <- split_url(url),
         {:ok, sock} <-
           :ssl.connect(
             host_charlist(host),
             port,
             [{:verify, :verify_none}, {:active, false}, {:binary, true}]
           ) do
      try do
        request = [
          "POST ",
          path,
          " HTTP/1.1\r\n",
          Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
          "Host: ",
          host,
          "\r\n",
          "Content-Length: ",
          Integer.to_string(byte_size(body)),
          "\r\n",
          "Connection: close\r\n\r\n",
          body
        ]

        with :ok <- :ssl.send(sock, IO.iodata_to_binary(request)),
             {:ok, {status, response_headers, response_body}} <- read_response(sock) do
          {:ok, status, response_headers, response_body}
        else
          {:error, reason} -> {:error, reason}
        end
      after
        :ssl.close(sock)
      end
    end
  end

  @doc false
  def init, do: :ok

  defp split_url("https://" <> rest) do
    case :binary.split(rest, "/") do
      [authority] -> {:ok, split_authority(authority, "/")}
      [authority, path] -> {:ok, split_authority(authority, "/" <> path)}
    end
  end

  defp split_url(_url), do: {:error, :unsupported_url}

  defp split_authority(authority, path) do
    case :binary.split(authority, ":") do
      [host] -> {host, 443, path}
      [host, port] -> {host, to_integer(port), path}
    end
  end

  defp host_charlist(binary), do: host_charlist(binary, byte_size(binary) - 1, [])

  defp host_charlist(_binary, -1, acc), do: acc

  defp host_charlist(binary, index, acc) do
    host_charlist(binary, index - 1, [:binary.at(binary, index) | acc])
  end

  defp to_integer(binary), do: to_integer(binary, 0)

  defp to_integer(<<digit, rest::binary>>, acc) when digit in ?0..?9 do
    to_integer(rest, acc * 10 + digit - ?0)
  end

  defp to_integer(_binary, acc), do: acc

  defp read_response(sock) do
    with {:ok, head, tail} <- read_head(sock, <<>>) do
      [status_line | header_lines] = :binary.split(head, "\r\n", [:global])
      [_, status | _] = :binary.split(status_line, " ", [:global])
      status = to_integer(status)
      headers = parse_header_lines(header_lines, [])

      case content_length(headers) do
        {:known, length} ->
          case read_body(sock, tail, length) do
            {:ok, body} -> {:ok, {status, headers, body}}
            {:error, reason} -> {:error, reason}
          end

        :unknown ->
          case transfer_encoding(headers) do
            :chunked ->
              body = read_until_closed(sock, tail) |> decode_chunked()
              {:ok, {status, headers, body}}

            :unknown ->
              {:ok, {status, headers, read_until_closed(sock, tail)}}
          end
      end
    end
  end

  defp read_head(sock, acc) do
    case :ssl.recv(sock, 0) do
      {:ok, data} ->
        buffer = acc <> data

        case :binary.match(buffer, "\r\n\r\n") do
          :nomatch ->
            read_head(sock, buffer)

          {index, _} ->
            {:ok, binary_part(buffer, 0, index),
             binary_part(buffer, index + 4, byte_size(buffer) - index - 4)}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_header_lines([], acc), do: acc

  defp parse_header_lines([line | rest], acc) do
    case :binary.split(line, ": ") do
      [name, value] -> parse_header_lines(rest, [{downcase(name), value} | acc])
      _ -> parse_header_lines(rest, acc)
    end
  end

  defp downcase(<<>>), do: <<>>

  defp downcase(<<char, rest::binary>>) when char >= ?A and char <= ?Z do
    <<char + 32>> <> downcase(rest)
  end

  defp downcase(<<char, rest::binary>>), do: <<char>> <> downcase(rest)

  defp content_length([]), do: :unknown

  defp content_length([{"content-length", value} | _rest]), do: {:known, to_integer(value)}

  defp content_length([_header | rest]), do: content_length(rest)

  defp transfer_encoding([]), do: :unknown

  defp transfer_encoding([{"transfer-encoding", value} | _rest]) do
    case :binary.match(downcase(value), "chunked") do
      :nomatch -> :unknown
      {_, _} -> :chunked
    end
  end

  defp transfer_encoding([_header | rest]), do: transfer_encoding(rest)

  defp decode_chunked(buffer), do: decode_chunked(buffer, <<>>)

  defp decode_chunked(buffer, acc) do
    case :binary.split(buffer, "\r\n") do
      [size_line, rest] ->
        case hex_to_integer(size_line) do
          size when size == 0 ->
            acc

          size when is_integer(size) and size > 0 ->
            if byte_size(rest) >= size + 2 do
              chunk = binary_part(rest, 0, size)
              remainder = binary_part(rest, size + 2, byte_size(rest) - size - 2)
              decode_chunked(remainder, acc <> chunk)
            else
              acc <> rest
            end

          _ ->
            acc <> buffer
        end

      _ ->
        acc <> buffer
    end
  end

  defp hex_to_integer(binary), do: hex_to_integer(binary, -1)

  defp hex_to_integer(<<digit, rest::binary>>, acc) when digit in ?0..?9 do
    hex_to_integer(rest, accumulate_hex(acc, digit - ?0))
  end

  defp hex_to_integer(<<digit, rest::binary>>, acc) when digit in ?a..?f do
    hex_to_integer(rest, accumulate_hex(acc, digit - ?a + 10))
  end

  defp hex_to_integer(<<digit, rest::binary>>, acc) when digit in ?A..?F do
    hex_to_integer(rest, accumulate_hex(acc, digit - ?A + 10))
  end

  defp hex_to_integer(_binary, acc), do: acc

  defp accumulate_hex(-1, value), do: value
  defp accumulate_hex(acc, value), do: acc * 16 + value

  defp read_body(_sock, buffer, length) when byte_size(buffer) >= length do
    {:ok, binary_part(buffer, 0, length)}
  end

  defp read_body(sock, buffer, length) do
    case :ssl.recv(sock, length - byte_size(buffer)) do
      {:ok, data} -> read_body(sock, buffer <> data, length)
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_until_closed(sock, buffer) do
    case :ssl.recv(sock, 0) do
      {:ok, data} -> read_until_closed(sock, buffer <> data)
      {:error, _reason} -> buffer
    end
  end
end
