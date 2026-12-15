defmodule Hermetic.DoctestTest do
  use ExUnit.Case, async: true

  # The examples in the docs, run.
  doctest Hermetic
  doctest Hermetic.Contract
end
