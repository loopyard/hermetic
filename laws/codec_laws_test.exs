defmodule Hermetic.CodecLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Codec

  @moduletag timeout: :infinity

  # T: every type Hermetic.Contract.type!/3 produces, and more: options are
  # any proper list of {atom, integer} (type!/3 only keeps known keys, sorted,
  # without defaults), one_of values are any proper list, and a map's field
  # names are any terms.
  def type?({:string, opts}), do: options?(opts)
  def type?({:binary, opts}), do: options?(opts)
  def type?({:integer, opts}), do: options?(opts)
  def type?({:float, opts}), do: options?(opts)
  def type?({:boolean, opts}), do: options?(opts)
  def type?({:plain, opts}), do: options?(opts)

  def type?({:one_of, values}), do: proper?(values)
  def type?({:optional, type}), do: type?(type)
  def type?({:list, type, opts}), do: type?(type) and options?(opts)
  def type?({:map, fields}), do: fields?(fields)
  def type?({:map_of, key, value, opts}), do: type?(key) and type?(value) and options?(opts)
  def type?({:tuple, types}), do: types?(types)
  def type?(_), do: false

  def types?([]), do: true
  def types?([type | rest]), do: type?(type) and types?(rest)
  def types?(_), do: false

  def fields?([]), do: true
  def fields?([{_name, type} | rest]), do: type?(type) and fields?(rest)
  def fields?(_), do: false

  def options?([]), do: true
  def options?([{key, value} | rest]) when is_atom(key) and is_integer(value), do: options?(rest)
  def options?(_), do: false

  def proper?([]), do: true
  def proper?([_ | rest]), do: proper?(rest)
  def proper?(_), do: false

  def all_valid?(_type, []), do: true
  def all_valid?(type, [x | rest]), do: Codec.valid?(type, x) and all_valid?(type, rest)
  def all_valid?(_type, _), do: false

  # Plain data in which every part sits inside at most `length(room)`
  # lists and maps: no atoms but true, false and nil, and no tuples, pids,
  # references or funs. (`room` is a list so that Lean sees it shrink.)
  def plain_within?(v, _room)
      when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v) or v == [] or v == %{},
      do: true

  def plain_within?(v, [_ | room]) when is_list(v), do: plain_items?(v, room)
  def plain_within?(v, [_ | room]) when is_map(v), do: plain_pairs?(:maps.to_list(v), room)
  def plain_within?(_v, _room), do: false

  def plain_items?([], _room), do: true
  def plain_items?([x | rest], room), do: plain_within?(x, room) and plain_items?(rest, room)
  def plain_items?(_, _room), do: false

  def plain_pairs?([], _room), do: true

  def plain_pairs?([{k, x} | rest], room),
    do: plain_within?(k, room) and plain_within?(x, room) and plain_pairs?(rest, room)

  def plain_pairs?(_, _room), do: false

  @sixteen List.duplicate(:level, 16)

  laws "codec" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Stream.Reducers.zip_with/2)
    postlude("codec_lean")

    # B1
    law(valid_total(type, v),
      requires: type?(type),
      ensures: is_boolean(Codec.valid?(type, v)),
      proof: ~LEAN"""
      exact t_valid_total type v requires
      """
    )

    # B2
    law(binary_bound(n, v),
      requires: Codec.valid?({:binary, [max: n]}, v),
      ensures: is_binary(v) and byte_size(v) <= n,
      proof: ~LEAN"""
      exact t_binary_bound n v requires
      """
    )

    law(string_bound(n, v),
      requires: Codec.valid?({:string, [max: n]}, v),
      ensures: is_binary(v) and byte_size(v) <= n,
      proof: ~LEAN"""
      exact t_string_bound n v requires
      """
    )

    law(integer_bound(v),
      requires: Codec.valid?({:integer, []}, v),
      ensures:
        is_integer(v) and v >= -9_223_372_036_854_775_808 and v < 9_223_372_036_854_775_808,
      proof: ~LEAN"""
      exact t_integer_bound v requires
      """
    )

    # Without n >= 0 this law is false for valid?/2 itself: with a negative
    # max the empty list is valid, and length([]) = 0 > max (n = -1, v = []).
    # Contract.type!/3 now refuses a negative max:, so every type it
    # produces has n >= 0; the law ranges over valid?/2's inputs, not only
    # type!/3's, so it keeps the condition.
    law(list_bound(type, n, v),
      requires: is_integer(n) and n >= 0 and Codec.valid?({:list, type, [max: n]}, v),
      ensures: proper?(v) and length(v) <= n and all_valid?(type, v),
      proof: ~LEAN"""
      exact t_list_bound type n v requires
      """
    )

    law(map_of_bound(key, value, n, v),
      requires: Codec.valid?({:map_of, key, value, [max: n]}, v),
      ensures: is_map(v) and map_size(v) <= n,
      proof: ~LEAN"""
      exact t_map_of_bound key value n v requires
      """
    )

    # B3
    law(plain_shape(n, v),
      requires: Codec.valid?({:plain, [max: n]}, v),
      ensures: plain_within?(v, @sixteen),
      proof: ~LEAN"""
      exact t_plain_shape n v requires
      """
    )

    # B4
    law(plain_total(v, depth),
      requires: is_integer(depth),
      ensures: is_boolean(Codec.plain?(v, depth)),
      proof: ~LEAN"""
      exact t_plain_total v depth requires
      """
    )
  end
end
