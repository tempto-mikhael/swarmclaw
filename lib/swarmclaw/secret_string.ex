defmodule Swarmclaw.SecretString do
  @moduledoc """
  An opaque wrapper for sensitive strings (API keys, tokens, passwords).

  Prevents accidental leakage in:
  - Logger output
  - GenServer crash dumps (inspect)
  - IO.inspect / dbg
  - String interpolation
  - Telemetry metadata

  ## Usage

      iex> secret = SecretString.wrap("sk-123456789abcdef")
      iex> inspect(secret)
      "\"[REDACTED]\""
      iex> SecretString.expose(secret)
      "sk-123456789abcdef"

  ## Design
  - `Inspect` protocol: always returns `"[REDACTED]"`
  - `String.Chars` protocol: always returns `"[REDACTED]"`
  - `Jason.Encoder` protocol: encodes as `"[REDACTED]"`
  - `expose/1` is the only way to get the raw value (explicit intent)
  - `wrap/1` is idempotent (wrapping a SecretString returns itself)
  - `empty?/1` checks if the underlying value is nil or ""
  """

  @enforce_keys [:__secret__]
  defstruct [:__secret__]

  @type t :: %__MODULE__{__secret__: binary() | nil}

  @doc "Wrap a plain string as a SecretString. Idempotent."
  @spec wrap(binary() | nil | t()) :: t()
  def wrap(%__MODULE__{} = already), do: already
  def wrap(value) when is_binary(value), do: %__MODULE__{__secret__: value}
  def wrap(nil), do: %__MODULE__{__secret__: nil}

  @doc "Expose the raw secret value. Use only where the actual value is needed (HTTP headers, etc.)."
  @spec expose(t() | binary() | nil) :: binary() | nil
  def expose(%__MODULE__{__secret__: value}), do: value
  def expose(value) when is_binary(value), do: value
  def expose(nil), do: nil

  @doc "Check if the secret is empty or nil."
  @spec empty?(t() | binary() | nil) :: boolean()
  def empty?(%__MODULE__{__secret__: nil}), do: true
  def empty?(%__MODULE__{__secret__: ""}), do: true
  def empty?(%__MODULE__{}), do: false
  def empty?(nil), do: true
  def empty?(""), do: true
  def empty?(v) when is_binary(v), do: false

  @doc """
  Return a masked preview: first 4 chars + "..." for debugging.
  Only use in controlled debug contexts, never in production logs.
  """
  @spec masked(t()) :: String.t()
  def masked(%__MODULE__{__secret__: nil}), do: "[nil]"
  def masked(%__MODULE__{__secret__: v}) when byte_size(v) <= 4, do: "[REDACTED]"
  def masked(%__MODULE__{__secret__: v}), do: String.slice(v, 0, 4) <> "..."

  defimpl Inspect do
    def inspect(_secret, _opts), do: "\"[REDACTED]\""
  end

  defimpl String.Chars do
    def to_string(_secret), do: "[REDACTED]"
  end
end

# Jason.Encoder — if Jason is available
if Code.ensure_loaded?(Jason.Encoder) do
  defimpl Jason.Encoder, for: Swarmclaw.SecretString do
    def encode(_secret, opts) do
      Jason.Encoder.encode("[REDACTED]", opts)
    end
  end
end
