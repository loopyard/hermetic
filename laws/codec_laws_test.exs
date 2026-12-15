# Lean laws (through Lynx) for what Hermetic.Codec does with incoming data.
# Proofs are in codec_lean/: CodecLemmas.lean (valid?/2, plain?/2) and
# CodecEntry.lean (reply/2, hello/2, message/4).
#
# What is proved:
#   * valid?/2 returns a boolean for every well-formed type (type?/1) and any
#     value, and the bounds a type promises hold (B1-B4).
#   * reply/2, for every entry whose :replies is a map from any names to field
#     lists (entry?/1) and ANY reply term: returns :ok or {:error, _}, never
#     raises; and :ok only for a bare name whose reply has no fields, or
#     {name, v1, ..., vn} whose reply has exactly n fields, each value valid.
#   * hello/2, for fields nil or any proper list of {name, type?} (names of any
#     kind, repeats allowed) and ANY hello term: never raises; with a field list,
#     :ok only for a map, not a struct, whose every key is exactly (===) a
#     field's name, whose every field present holds a valid value, and whose
#     every field left out is {:optional, _}; with nil, :ok exactly when the
#     hello is %{}.
#   * message/4 for the Contract module below, for ANY kind, sender and message
#     term: returns {:ok, entry} or {:error, _}, never raises; and {:ok, entry}
#     only when entry is the contract's entry for the message's name, of that
#     kind, that sender may send, with one valid value per field.
#
# What is left out:
#   * message/4 for other contracts. Lynx resolves the dynamic call
#     contract.__hermetic__(:messages) only for modules declared with
#     dynamic/1, so a law cannot range over contract modules. The proof is
#     generic in the entry (message_found); only the lookup in this
#     contract's table (lookup_messages) is specific to it.
#   * reply/2 on an entry whose :replies is not a map, as a cast's nil is: it
#     raises BadMapError there. Peer only calls it with the entry of a call it
#     made, which message/4 checked is a call.
#   * hello/2 on fields that are not a proper list of 2-tuples: Map.new/1
#     raises there. Contract.hellos!/2 never builds such a list.
#   * Completeness: the laws say what :ok implies, not that every well-formed
#     reply, hello or message is accepted.
#   * Depth: the specs re-check values with valid?/2 inside Enum.all?/2, so
#     they run it at the same Lynx call depth as reply/2, hello/2 and
#     message/4 do; the laws hold at every depth past a bound.

defmodule Hermetic.CodecLawsTest.Contract do
  @moduledoc false
  # The contract the message/4 laws are about: a call with a reply, a cast
  # either side may send with a bounded string and an optional field, and a
  # cast with no fields.
  use Lynx.Recorder
  use Hermetic.Contract

  call(:ping, [n: :integer], from: :client, reply: [pong: [n: :integer], busy: []])
  cast(:note, [text: {:string, max: 64}, tag: {:optional, :integer}], from: :either)
  cast(:bye, [], from: :server)
end

defmodule Hermetic.CodecLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Codec
  alias Hermetic.CodecLawsTest.Contract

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

  # Entries as Hermetic.Contract.message!/2 builds them, and more: :name
  # is any term, a reply's name is any term and its fields' names are any
  # terms (`fields?/1`). Only :replies and :name are read by reply/2.
  def entry?(entry),
    do:
      is_map(entry) and is_map_key(entry, :name) and is_map_key(entry, :replies) and
        is_map(:erlang.map_get(:replies, entry)) and
        replies?(:maps.to_list(:erlang.map_get(:replies, entry)))

  def replies?([]), do: true
  def replies?([{_name, fields} | rest]), do: fields?(fields) and replies?(rest)
  def replies?(_), do: false

  def outcome?(:ok), do: true
  def outcome?({:error, _}), do: true
  def outcome?(_), do: false

  # What reply/2 lets through: a bare name whose reply has no fields, or
  # {name, v1, ..., vn} whose reply has n fields, each value valid.
  def reply_allowed?(replies, r) when is_atom(r) and r not in [nil, true, false],
    do: :maps.find(r, replies) === {:ok, []}

  def reply_allowed?(replies, r) when is_tuple(r) and tuple_size(r) > 1 do
    [name | values] = :erlang.tuple_to_list(r)

    case :maps.find(name, replies) do
      {:ok, fields} -> fields_allowed?(fields, values)
      :error -> false
    end
  end

  def reply_allowed?(_replies, _r), do: false

  def fields_allowed?(fields, values),
    do:
      length(fields) === length(values) and
        Enum.all?(Enum.zip(fields, values), fn {{_field, type}, v} -> Codec.valid?(type, v) end)

  def named?(_key, []), do: false
  def named?(key, [{name, _type} | rest]), do: key === name or named?(key, rest)

  def all_named?([], _fields), do: true
  def all_named?([key | rest], fields), do: named?(key, fields) and all_named?(rest, fields)

  def hello_field_ok?(hello, field, type) do
    case :maps.find(field, hello) do
      {:ok, v} -> Codec.valid?(type, v)
      :error -> match?({:optional, _}, type)
    end
  end

  # What hello/2 lets through for a field list: a map, not a struct, whose
  # every key is a field's name; each field present holds a valid value,
  # and each field left out is {:optional, _}.
  def hello_allowed?(fields, hello),
    do:
      is_map(hello) and not is_struct(hello) and all_named?(:maps.keys(hello), fields) and
        Enum.all?(fields, fn {field, type} -> hello_field_ok?(hello, field, type) end)

  # What message/4 lets through for Contract: the message's name has an
  # entry, of that kind, that `from` may send, and its values are valid for
  # the entry's fields, one each (a bare name for no fields).
  def message_allowed?({:error, _}, _kind, _from, _message), do: true

  def message_allowed?({:ok, entry}, kind, from, message) do
    case name_values(message) do
      {:ok, name, values} ->
        :maps.find(name, Contract.__hermetic__(:messages)) === {:ok, entry} and
          :erlang.map_get(:kind, entry) === kind and
          (:erlang.map_get(:from, entry) === from or :erlang.map_get(:from, entry) === :either) and
          fields_allowed?(:erlang.map_get(:fields, entry), values)

      :error ->
        false
    end
  end

  def message_allowed?(_result, _kind, _from, _message), do: false

  def name_values(m) when is_atom(m) and m not in [nil, true, false], do: {:ok, m, []}

  def name_values(m) when is_tuple(m) and tuple_size(m) > 1 do
    case :erlang.tuple_to_list(m) do
      [name | values] when is_atom(name) -> {:ok, name, values}
      _ -> :error
    end
  end

  def name_values(_m), do: :error

  @sixteen List.duplicate(:level, 16)

  laws "codec" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Stream.Reducers.zip_with/2)
    cutoff(&Range.to_list/1)
    dynamic(&Contract.__hermetic__/1)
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

    law(reply_total(entry, r),
      requires: entry?(entry),
      ensures: outcome?(Codec.reply(entry, r)),
      proof: ~LEAN"""
      exact t_reply_total entry r requires
      """
    )

    law(reply_sound(entry, r),
      requires: entry?(entry),
      ensures:
        Codec.reply(entry, r) !== :ok or
          reply_allowed?(:erlang.map_get(:replies, entry), r),
      proof: ~LEAN"""
      exact t_reply_sound entry r requires
      """
    )

    law(hello_total(fields, hello),
      requires: fields === nil or fields?(fields),
      ensures: outcome?(Codec.hello(fields, hello)),
      proof: ~LEAN"""
      exact t_hello_total fields hello requires
      """
    )

    law(hello_sound(fields, hello),
      requires: fields?(fields),
      ensures: Codec.hello(fields, hello) !== :ok or hello_allowed?(fields, hello),
      proof: ~LEAN"""
      exact t_hello_sound fields hello requires
      """
    )

    law(message_sound(kind, from, message),
      ensures:
        message_allowed?(Codec.message(Contract, kind, from, message), kind, from, message),
      proof: ~LEAN"""
      exact t_message_sound kind «from» message
      """
    )

    law(hello_nil(hello),
      ensures: Codec.hello(nil, hello) === :ok === (hello === %{}),
      proof: ~LEAN"""
      exact t_hello_nil hello canonical_hello
      """
    )
  end
end
