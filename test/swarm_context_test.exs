defmodule Swarmclaw.Swarm.ContextTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Swarm.Context

  test "composes prompt with inline text context" do
    {composed, meta} =
      Context.compose("base prompt", [
        %{"type" => "text", "content" => "inline details"}
      ])

    assert String.contains?(composed, "base prompt")
    assert String.contains?(composed, "inline details")
    assert meta.count == 1
    assert "text" in meta.types
  end

  test "composes csv and image file contexts" do
    tmp_dir = System.tmp_dir!()
    csv = Path.join(tmp_dir, "swarm_ctx_test.csv")
    image = Path.join(tmp_dir, "swarm_ctx_test.png")

    File.write!(csv, "name,score\nalpha,10\nbeta,9\n")
    File.write!(image, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>)

    {composed, meta} =
      Context.compose("prompt", [
        %{"type" => "file", "path" => csv},
        %{"type" => "file", "path" => image}
      ])

    assert String.contains?(composed, "CSV Path")
    assert String.contains?(composed, "Image Path")
    assert meta.count == 2
    assert "csv" in meta.types
    assert "image" in meta.types
  end

  test "handles missing files without crashing" do
    {composed, meta} =
      Context.compose("prompt", [
        %{"type" => "file", "path" => "F:/does-not-exist/some.csv"}
      ])

    assert String.contains?(composed, "Missing file")
    assert meta.count == 1
    assert "file_missing" in meta.types
  end

  test "supports uploaded csv context via base64 payload" do
    csv = "name,score\nalpha,10\n"

    {composed, meta} =
      Context.compose("prompt", [
        %{
          "type" => "upload",
          "name" => "scores.csv",
          "mime" => "text/csv",
          "content_base64" => Base.encode64(csv)
        }
      ])

    assert String.contains?(composed, "Uploaded CSV")
    assert "csv_upload" in meta.types
  end

  test "supports uploaded image context via base64 payload" do
    image_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>

    {composed, meta} =
      Context.compose("prompt", [
        %{
          "type" => "upload",
          "name" => "shot.png",
          "mime" => "image/png",
          "content_base64" => Base.encode64(image_bytes)
        }
      ])

    assert String.contains?(composed, "Uploaded image")
    assert "image_upload" in meta.types
  end
end
