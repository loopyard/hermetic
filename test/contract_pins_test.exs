defmodule Hermetic.ContractPinsTest.Rich do
  @moduledoc false
  use Hermetic.Contract, name: "pins.rich", pins: [amount: :cents, zone: [b: 2, a: 1]]

  hello [machine: {:string, max: 64}, region: {:optional, {:string, max: 32}}], from: :client
  hello [build: :integer], from: :server

  call :charge, [card: {:string, max: 32}, cents: {:integer, min: 1, max: 1_000_000}],
    from: :client,
    reply: [charged: [id: {:binary, max: 16}], declined: [why: {:one_of, [:funds, "other", 3]}]]

  call :report, [], from: :server, reply: [ok: [facts: {:plain, max: 100}]]

  cast :tick,
       [
         at: :float,
         on: :boolean,
         tags: {:list, {:string, max: 8}, max: 4},
         meta: {:map, [z: :integer, a: {:optional, :binary}]},
         index: {:map_of, :string, {:tuple, [:integer, :float]}, max: 10}
       ],
       from: :either

  cast :bare, [], from: :server
end

defmodule Hermetic.ContractPinsTest.Plain do
  @moduledoc false
  use Hermetic.Contract

  cast :ping, [n: :integer], from: :client
end

defmodule Hermetic.ContractPinsTest do
  @moduledoc """
  The wire, pinned. A contract's fingerprint and shape are what peers send
  each other; for the same contract source they must not change, ever,
  without the other end changing with them. These values are what the
  code produced before the contract and router rework (#38).
  """
  use ExUnit.Case, async: true

  alias Hermetic.ContractPinsTest.{Plain, Rich}

  @pinned [
    {Hermetic.Test.V1, "mNq45kA0IcVLWY-Y",
     "98dab8e6403421c54b598f98a9555a305951f737ab4fbf3fd1ef717e40cb4cd7"},
    {Rich, "dbve2Is0GFoCkGRy",
     "75bbded88b34185a029064720ad919782781e5ac436de51337fcd693413e78d6"},
    {Plain, "EMIQtDjUh77ohnPs",
     "10c210b438d487bee88673ecad929ea27b38314377ea625037bf77978b673dfd"}
  ]

  defp shape_hash(shape),
    do: :crypto.hash(:sha256, Hermetic.Canonical.encode(shape)) |> Base.encode16(case: :lower)

  for {contract, fingerprint, shape} <- @pinned do
    test "#{inspect(contract)} keeps its fingerprint and canonical shape" do
      contract = unquote(contract)
      assert contract.__hermetic__(:fingerprint) == unquote(fingerprint)
      assert shape_hash(contract.__hermetic__(:shape)) == unquote(shape)
    end
  end
end
