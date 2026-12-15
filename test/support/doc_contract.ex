defmodule Relay.Protocol do
  @moduledoc false
  # The contract in Hermetic.Contract's moduledoc, as written, for its
  # doctests (test/doctest_test.exs).
  use Hermetic.Contract

  call :grant, [host: {:string, max: 253}, key: {:binary, max: 64}],
    from: :client,
    reply: [granted: [grant: {:binary, max: 4096}], refused: []]

  cast :revoke, [host: {:string, max: 253}], from: :server
end
