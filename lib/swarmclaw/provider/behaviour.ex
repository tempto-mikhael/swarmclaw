defmodule Swarmclaw.Provider do
  @moduledoc """
  Replaces the Rust trait `Provider`.
  All LLM Providers must implement this behavior.
  """
  
  @type message :: {:user, String.t()} | {:assistant, String.t()} | {:system, String.t()}
  @type provider_options :: Keyword.t()
  @type tool_call :: %{
          optional(String.t()) => term()
        }
  @type provider_response :: String.t() | %{optional(String.t()) => term()}

  @callback predict(system_prompt :: String.t(), history :: [message], options :: provider_options()) ::
              {:ok, provider_response()} | {:error, term()}

  @callback predict_stream(system_prompt :: String.t(), history :: [message], options :: provider_options()) ::
              Enumerable.t()
end
