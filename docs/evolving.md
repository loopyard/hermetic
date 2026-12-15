# Changing a contract

Hermetic has no version numbers. A contract is its name, its pins and its
shape, and two peers speak the messages their shapes describe alike. This
page is how to change one without surprising the peers already running.
Nothing here is required; it is what has worked.

## What happens when shapes differ

| you change | peers built before and after |
|---|---|
| add a message | share everything else; the new one is `{:error, :not_shared}` to send until both have it |
| remove a message | share everything else; the old side gets `:not_shared` for it |
| change a message (a field, a type, a size, a reply) | that message is not shared until both sides have the change |
| the hello | each side checks the hello it gets against its own contract, so a hello the other side refuses refuses the connection |
| a pin, or the name | nothing is shared: they refuse each other (`:contract_mismatch`, `:wrong_contract`) |

## Add, don't change

A message that changes stops working between old and new peers until
both are deployed. A new message beside the old one keeps the old one
working:

```elixir
call :grant, [host: {:string, max: 253}], from: :client, reply: [granted: [until: :integer]]
call :grant_in, [host: {:string, max: 253}, region: {:string, max: 8}],
  from: :client, reply: [granted: [until: :integer]]
```

New code tries `:grant_in` and, on `{:error, :not_shared}`, falls back to
`:grant`. `:not_shared` is said before anything is sent, so the fallback
is always safe. Remove `:grant` once nothing old is left.

## When meaning changes, change a name

A shape can't see meaning. If `amount` goes from cents to dollars, the
shape is the same and the contract isn't. Make the change visible:

- one field: rename it (`amount` to `amount_cents`), which changes that
  message's shape;
- a whole contract: change a pin (`pins: [amount: :cents]`) or the name
  (`name: "Payments.V2"`), so old and new refuse each other outright.

If you want a version number, a pin is where it goes:
`pins: [revision: 3]`. Hermetic reads nothing into it; it only won't let
two sides with different pins talk.

## Renaming the module

The name defaults to the module's. Moving `Payments.Contract` to
`Billing.Contract` would make it a different contract to peers built
before; say the old name to keep it: `use Hermetic.Contract, name:
"Payments.Contract"`.

## Holding yourself to it

`Hermetic.Contract.diff/2` compares two contracts. Keep the shape of
what's in production in your repository and test against it, so a
change that stops sharing a message fails the build instead of a peer:

```elixir
test "still shares everything production speaks" do
  published = "test/contracts/payments.etf" |> File.read!() |> :erlang.binary_to_term()
  diff = Hermetic.Contract.diff(published, Payments.Contract)

  # same? covers the name, pins and hellos: a hello that now needs a
  # field refuses every peer built before it.
  assert diff.same?
  assert diff.changed == []
  assert diff.only_left == []
end
```

Write the file when you deploy:
`File.write!("test/contracts/payments.etf", :erlang.term_to_binary(Hermetic.Contract.shape(Payments.Contract)))`.
