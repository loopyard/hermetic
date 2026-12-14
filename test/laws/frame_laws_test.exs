defmodule Hermetic.FrameLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Frame

  @moduletag timeout: :infinity

  # Narrowed from "every field list": only the fields that read no atom.
  # Lynx cuts off :unicode.characters_to_binary/2 (the latin1 atom tags,
  # 115 and 100, read by {:atom, _}, :atom and the nil fallback of
  # {:mac, _}) and :erlang.binary_to_existing_atom/2 (bare :atom), so a
  # law over atom-reading fields cannot be proved in the model.
  def plain_field?(:int), do: true
  def plain_field?({:binary, min, max}), do: is_integer(min) and is_integer(max)
  def plain_field?(_), do: false

  def plain_fields?([]), do: true
  def plain_fields?([field | rest]), do: plain_field?(field) and plain_fields?(rest)
  def plain_fields?(_), do: false

  def read_result?(:error), do: true
  def read_result?({:ok, tuple}), do: is_tuple(tuple)
  def read_result?(_), do: false

  def head_result?(:error), do: true
  def head_result?({:ok, values}), do: is_list(values)
  def head_result?(_), do: false

  laws "frame" do
    cutoff_impls(Enumerable, except: [List])
    cutoff(&:unicode.characters_to_binary/2)
    cutoff(&:erlang.binary_to_existing_atom/2)
    postlude("frame_lean")

    law(read_total(frame, fields),
      requires: is_binary(frame) and plain_fields?(fields),
      ensures: read_result?(Frame.read(frame, fields)),
      proof: ~LEAN"""
      exact t_read_total frame fields requires
      """
    )

    law(head_total(frame, arity, fields),
      requires: is_binary(frame) and plain_fields?(fields),
      ensures: head_result?(Frame.head(frame, arity, fields)),
      proof: ~LEAN"""
      exact t_head_total frame arity fields requires
      """
    )
  end
end
