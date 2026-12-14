defmodule Hermetic.Sealed do
  @moduledoc false
  # Options carried where something may print them (a supervisor's child
  # spec, its reports, :sys.get_status under Erlang's ~p): encrypted with
  # a key this BEAM makes once and keeps to itself, so what prints is
  # ciphertext, whatever prints it. Plain data, not a function, so a child
  # spec still starts after the code that made it is upgraded.
  defstruct [:iv, :bytes]

  @key {__MODULE__, :key}

  def seal(opts) do
    iv = :crypto.strong_rand_bytes(16)
    %__MODULE__{iv: iv, bytes: crypt(iv, :erlang.term_to_binary(opts))}
  end

  def open(%__MODULE__{iv: iv, bytes: bytes}), do: :erlang.binary_to_term(crypt(iv, bytes))

  defp crypt(iv, data), do: :crypto.crypto_one_time(:aes_256_ctr, key(), iv, data, true)

  @doc "Made once, as Hermetic starts, so every seal in this BEAM uses one key."
  def start, do: :persistent_term.put(@key, :crypto.strong_rand_bytes(32))

  defp key, do: :persistent_term.get(@key)

  defimpl Inspect do
    def inspect(_sealed, _opts), do: "#Hermetic.Sealed<...>"
  end
end
