defmodule Swarmclaw.Swarm.Context do
  @moduledoc """
  Normalizes heterogeneous context inputs for swarm runs.

  Supported inputs:
  - inline text snippets
  - file paths
    - text-like: .txt, .md, .json, .yml, .yaml, .log, .ex, .exs
    - csv: summarises header + first rows
    - images: metadata and optional base64 preview
  """

  @max_text_chars 4_000
  @max_csv_rows 12
  @max_csv_chars 5_000
  @max_image_b64_chars 4_096

  @text_exts ~w(.txt .md .json .yml .yaml .log .ex .exs .toml .ini .cfg .xml .html .csv)
  @image_exts ~w(.png .jpg .jpeg .gif .webp .bmp)

  @spec compose(binary(), list()) :: {binary(), map()}
  def compose(prompt, context_items) when is_binary(prompt) and is_list(context_items) do
    normalized =
      context_items
      |> Enum.map(&normalize_item/1)
      |> Enum.reject(&is_nil/1)

    if normalized == [] do
      {prompt, %{count: 0, types: []}}
    else
      block =
        normalized
        |> Enum.with_index(1)
        |> Enum.map_join("\n\n", fn {item, idx} ->
          "[Context #{idx} | #{item.type}]\n#{item.content}"
        end)

      {
        prompt <> "\n\n[Swarm contextual inputs]\n" <> block,
        %{
          count: length(normalized),
          types: normalized |> Enum.map(& &1.type) |> Enum.uniq()
        }
      }
    end
  end

  defp normalize_item(%{"type" => "text", "content" => content}) when is_binary(content) do
    %{type: "text", content: String.slice(content, 0, @max_text_chars)}
  end

  defp normalize_item(%{"type" => "file", "path" => path} = item) when is_binary(path) do
    include_image_b64 = Map.get(item, "include_image_base64", false)

    case normalize_file(path, include_image_b64) do
      {:ok, normalized} -> normalized
      _ -> nil
    end
  end

  defp normalize_item(%{"type" => "upload", "name" => name, "mime" => mime, "content_base64" => b64})
       when is_binary(name) and is_binary(mime) and is_binary(b64) do
    normalize_upload(name, mime, b64)
  end

  defp normalize_item(path) when is_binary(path), do: normalize_item(%{"type" => "file", "path" => path})
  defp normalize_item(_), do: nil

  defp normalize_upload(name, mime, b64) do
    ext = name |> Path.extname() |> String.downcase()

    case Base.decode64(b64) do
      {:ok, bytes} ->
        cond do
          mime == "text/csv" or ext == ".csv" ->
            csv_from_upload(name, bytes)

          String.starts_with?(mime, "text/") or ext in @text_exts ->
            text_from_upload(name, bytes)

          String.starts_with?(mime, "image/") or ext in @image_exts ->
            image_from_upload(name, mime, bytes)

          true ->
            %{type: "binary_upload", content: "Uploaded file: #{name}\nMIME: #{mime}\nSize: #{byte_size(bytes)} bytes"}
        end

      _ ->
        %{type: "upload_error", content: "Invalid base64 upload payload for #{name}"}
    end
  end

  defp text_from_upload(name, bytes) do
    text = String.slice(to_string(bytes), 0, @max_text_chars)
    %{type: "text_upload", content: "Uploaded text: #{name}\n#{text}"}
  end

  defp csv_from_upload(name, bytes) do
    body = to_string(bytes)
    lines = String.split(body, ~r/\r?\n/, trim: true)
    header = Enum.at(lines, 0, "")
    rows = lines |> Enum.drop(1) |> Enum.take(@max_csv_rows)

    preview =
      ["Uploaded CSV: #{name}", "Header: #{header}", "Rows:"] ++ rows
      |> Enum.join("\n")
      |> String.slice(0, @max_csv_chars)

    %{type: "csv_upload", content: preview}
  end

  defp image_from_upload(name, mime, bytes) do
    encoded = Base.encode64(bytes) |> String.slice(0, @max_image_b64_chars)

    %{type: "image_upload", content: "Uploaded image: #{name}\nMIME: #{mime}\nSize: #{byte_size(bytes)} bytes\nBase64Preview: #{encoded}"}
  end

  defp normalize_file(path, include_image_b64) do
    trimmed = String.trim(path)

    cond do
      trimmed == "" ->
        {:error, :empty_path}

      not File.exists?(trimmed) ->
        {:ok, %{type: "file_missing", content: "Missing file: #{trimmed}"}}

      image_path?(trimmed) ->
        image_context(trimmed, include_image_b64)

      csv_path?(trimmed) ->
        csv_context(trimmed)

      text_like_path?(trimmed) ->
        text_context(trimmed)

      true ->
        generic_file_context(trimmed)
    end
  end

  defp text_context(path) do
    case File.read(path) do
      {:ok, body} ->
        {:ok,
         %{
           type: "text_file",
           content: "Path: #{path}\n" <> String.slice(body, 0, @max_text_chars)
         }}

      {:error, reason} ->
        {:ok, %{type: "file_error", content: "Failed to read #{path}: #{inspect(reason)}"}}
    end
  end

  defp csv_context(path) do
    case File.read(path) do
      {:ok, body} ->
        lines = String.split(body, ~r/\r?\n/, trim: true)
        header = Enum.at(lines, 0, "")
        rows = lines |> Enum.drop(1) |> Enum.take(@max_csv_rows)

        preview =
          ["CSV Path: #{path}", "Header: #{header}", "Rows:"] ++ rows
          |> Enum.join("\n")
          |> String.slice(0, @max_csv_chars)

        {:ok, %{type: "csv", content: preview}}

      {:error, reason} ->
        {:ok, %{type: "file_error", content: "Failed to read #{path}: #{inspect(reason)}"}}
    end
  end

  defp image_context(path, include_image_b64) do
    case File.stat(path) do
      {:ok, stat} ->
        mime = mime_for_path(path)

        base =
          "Image Path: #{path}\nMIME: #{mime}\nSize: #{stat.size} bytes\n" <>
            "Note: Image passed as metadata context."

        content =
          if include_image_b64 do
            case File.read(path) do
              {:ok, bytes} ->
                encoded = Base.encode64(bytes) |> String.slice(0, @max_image_b64_chars)
                base <> "\nBase64Preview: #{encoded}"

              _ ->
                base
            end
          else
            base
          end

        {:ok, %{type: "image", content: content}}

      {:error, reason} ->
        {:ok, %{type: "file_error", content: "Failed to stat #{path}: #{inspect(reason)}"}}
    end
  end

  defp generic_file_context(path) do
    case File.stat(path) do
      {:ok, stat} ->
        {:ok,
         %{
           type: "binary_file",
           content: "File Path: #{path}\nExtension: #{Path.extname(path)}\nSize: #{stat.size} bytes"
         }}

      {:error, reason} ->
        {:ok, %{type: "file_error", content: "Failed to stat #{path}: #{inspect(reason)}"}}
    end
  end

  defp text_like_path?(path), do: ext(path) in @text_exts
  defp csv_path?(path), do: ext(path) == ".csv"
  defp image_path?(path), do: ext(path) in @image_exts

  defp ext(path), do: path |> Path.extname() |> String.downcase()

  defp mime_for_path(path) do
    case ext(path) do
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".gif" -> "image/gif"
      ".webp" -> "image/webp"
      ".bmp" -> "image/bmp"
      _ -> "application/octet-stream"
    end
  end
end
