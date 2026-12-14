defmodule Hermetic.Sealed do
  @moduledoc false
  # Options carried where something may print them (a supervisor's child
  # spec, its reports, :sys.get_status under Erlang's ~p): encrypted with
  # a key this BEAM makes once and keeps to itself, so what prints is
  # ciphertext, whatever prints it. Plain data, not a function, so a child
  # spec still starts after the code that made it is upgraded.
  defstruct [:iv, :bytes]

  @type t :: %__MODULE__{iv: binary(), bytes: binary()}

  @key {__MODULE__, :key}

  @spec seal(keyword()) :: t()
  def seal(opts) do
    iv = :crypto.strong_rand_bytes(16)
    %__MODULE__{iv: iv, bytes: crypt(iv, :erlang.term_to_binary(opts))}
  end

  @spec open(t()) :: keyword()
  def open(%__MODULE__{iv: iv, bytes: bytes}) do
    :erlang.binary_to_term(crypt(iv, bytes))
  rescue
    ArgumentError ->
      reraise ArgumentError,
              "these Hermetic options were sealed in another BEAM (another node, or before " <>
                "it restarted) and only open in the one that sealed them; give the child " <>
                "spec its options again where it starts",
              __STACKTRACE__
  end

  defp crypt(iv, data), do: :crypto.crypto_one_time(:aes_256_ctr, key(), iv, data, true)

  # Made once per BEAM, the first time it is needed (or as Hermetic
  # starts), and kept across restarts of Hermetic, so a child spec sealed
  # before one still opens after it.
  @spec start() :: binary()
  def start, do: key()

  defp key do
    with nil <- :persistent_term.get(@key, nil) do
      :global.trans(
        {@key, self()},
        fn ->
          with nil <- :persistent_term.get(@key, nil) do
            key = :crypto.strong_rand_bytes(32)
            :persistent_term.put(@key, key)
            key
          end
        end,
        [node()]
      )
    end
  end

  defimpl Inspect do
    def inspect(_sealed, _opts), do: "#Hermetic.Sealed<...>"
  end
end
