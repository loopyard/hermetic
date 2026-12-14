defmodule Hermetic.Sealed do
  @moduledoc false
  # Options carried where something may print them (a supervisor's child
  # spec, its reports): inspected, they show nothing, so the secret in
  # them doesn't either. Plain data, not a function, so a child spec still
  # starts after the code that made it is upgraded.
  defstruct [:opts]

  def seal(opts), do: %__MODULE__{opts: opts}
  def open(%__MODULE__{opts: opts}), do: opts

  defimpl Inspect do
    def inspect(_sealed, _opts), do: "#Hermetic.Sealed<...>"
  end
end
