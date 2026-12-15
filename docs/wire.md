# The wire, byte by byte

This page is for someone writing a second Hermetic peer, in Elixir or
in another language, without reading Hermetic's code. It describes
handshake revision 4, the one running in production. Every byte string
and every frame shape on it is checked against the code by
`test/wire_doc_test.exs`, so if the wire changes and this page doesn't,
CI fails.

Two things to know first:

- Every frame is one term in Erlang's external term format (ETF). A
  peer in another language needs an ETF encoder and a strict decoder.
  Nothing else is used, apart from the canonical encoding below, which
  is only hashed.
- The receiver is a BEAM node that decodes with `[:safe]`. An atom
  that the receiver doesn't already know makes the frame undecodable,
  and the connection is closed. Only send atoms that appear on this
  page or in the contract.

## A connection, start to end

```text
client                                              server
  |  TLS 1.3 handshake (transport :ssl)               |
  |-- {:hello, 4, name, fingerprint, nonce} --------->|  read as bytes
  |<- {:welcome, fingerprint, hello, nonce, proof} ---|  or {:refused, reason}
  |   check proof; only then decode the server's hello
  |-- {:proof, proof, payload} ---------------------->|  check proof; then decode
  |<- {:ready, payload, proof} -----------------------|  or {:refused, reason}
  |                                                   |  or {:refused, :replaced, proof}
  |-- :here ----------------------------------------->|  the server takes the id now
  |<========= calls, casts, acks, heartbeats ========>|
  |<- {:replaced, proof} -----------------------------|  only if a newer connection took the id
```

## Frames are length-prefixed and capped

Every frame is a 4-byte big-endian unsigned length, then that many
bytes of ETF.

```text
+----------------+---------------------------+
| length (u32 BE)| ETF term, starting 0x83   |
+----------------+---------------------------+
   4 bytes          length bytes
```

The length counts only the term, not the 4 bytes of the length itself.
The cap is applied to the length field. A frame over the cap is not
read: the receiver closes the connection without sending anything.

| When | Cap on the length | Set by |
|---|---|---|
| From connecting until the handshake is done | `max_hello_bytes`, 65,536 bytes | each side, for what it reads |
| From `:ready` on (the server: from sending it, the client: from reading it) | `max_frame_bytes`, 1,048,576 bytes | each side, for what it reads |

Neither cap is sent to the other side. The two sides must be configured
alike: a frame within the sender's `max_frame_bytes` and over the receiver's
closes the connection. A contract's shape is held under 48,000 bytes
when it compiles, so the handshake always fits under `max_hello_bytes`.

What else closes a connection: there is no goodbye frame. A peer just
closes the socket. It does so on a frame it refuses (see "What a
receiver refuses"), on nothing heard for `dead_after_ms`, on a write that
can't finish in `send_timeout`, and when a cast handler runs past
`cast_timeout`.

## TLS 1.3 carries it between machines

`transport: :tls` is the default. Plain TCP (`transport: :tcp`) is the
same framing with no TLS and an empty channel binding.

Only TLS 1.3 is offered, and a session that comes up as any other
version is closed. Which certificates are checked depends on how each
end was configured:

| Mode | The client checks | The server checks |
|---|---|---|
| `secret:` only | Nothing: `verify: :verify_none`. Sends SNI with the host name dialled (not for an IP address). | Shows a self-signed P-256 certificate it made when it started. Asks for no client certificate. |
| `identity:` | Shows its own certificate. The server's must chain to the root it was given and have extended key usage exactly `[serverAuth]`. No SNI and no host name check. | Shows its own certificate. Requires one from the client (`fail_if_no_peer_cert`), chaining to the root, with extended key usage exactly `[clientAuth]`. |
| Certificates in `socket:` | OTP's `verify_peer` against `cacertfile:`/`cacerts:`, host name checked against the name dialled. | Whatever `socket:` says; to count as knowing the client it must be `verify: :verify_peer, fail_if_no_peer_cert: true` with a CA. |
| `anyone: true` | Whatever `socket:` says; by default nothing. | Whatever `socket:` says; by default nothing. |

The proofs are tied to the TLS session by an exporter (RFC 8446,
section 7.5). Both ends compute it once the TLS handshake is done, and
it is the last element of the transcript T:

```vector tls.exporter.label
EXPERIMENTAL-hermetic
```

```vector tls.exporter.length
32
```

There is no context (the empty context). Over plain TCP and Unix
sockets the binding is the empty binary.

## Every frame is one Erlang term

These are the ETF encodings Hermetic's own encoder produces, which
another peer should produce too. A receiver decodes any valid ETF except
compressed terms (`0x83 0x50`), which are refused unread.

| Value | Tag | Layout after the tag |
|---|---|---|
| version | `83` | the first byte of every frame |
| integer 0..255 | `61` | 1 byte |
| integer that fits 32 bits signed | `62` | 4 bytes, big-endian, signed |
| larger integer | `6e` | 1 byte n, 1 byte sign, n bytes little-endian |
| float | `46` | 8 bytes, IEEE 754, big-endian |
| atom | `77` | 1 byte length, UTF-8 name (`76` with a 2-byte length) |
| binary (an Elixir string too) | `6d` | 4-byte length, bytes |
| tuple | `68` | 1 byte arity, elements |
| empty list | `6a` | nothing |
| list | `6c` | 4-byte count, elements, then the tail `6a` |
| map | `74` | 4-byte count, then key, value, key, value |

`nil`, `true` and `false` are atoms. A string is a binary, never a list.
Erlang encodes a list of small integers as `6b` (2-byte length, bytes);
a decoder must take that too.

A message is a tuple of its name and its fields, in the order the
contract lists them: `{:echo, "hi"}`. A message or a reply with no
fields is its bare name, `:refused`, never a one-element tuple.

## The canonical encoding is Hermetic's own

Fingerprints and proofs hash terms, and both sides must get the same
bytes on any OTP release, so these are hashed in an encoding of
Hermetic's own (`Hermetic.Canonical`), never in ETF. It is never sent.

Every value is a one-byte tag, a 4-byte big-endian size where there is
one, then the contents:

| Value | Tag | Size | Contents |
|---|---|---|---|
| atom | `a` (`61`) | bytes of the name | the name, UTF-8 |
| integer | `i` (`69`) | bytes of the text | the integer in decimal ASCII, `-` for negative |
| float | `f` (`66`) | none | 8 bytes, IEEE 754 big-endian |
| binary | `b` (`62`) | bytes | the bytes |
| list | `l` (`6c`) | number of elements | each element, encoded |
| tuple | `t` (`74`) | number of elements | each element, encoded |
| map | `m` (`6d`) | number of pairs | each key then its value, pairs sorted by the key's encoded bytes |

The pairs of a map are sorted by the bytes of the encoded key, compared
byte by byte, a shorter prefix first. Since an encoded key starts with
its tag and its size, a shorter key of the same kind comes first:
`"name"` sorts before `"hello"`. A size that doesn't fit 32 bits is
refused, never wrapped.

A worked example, `{:ok, -1, "hi", [1.5], %{"b" => true, "a" => nil}}`:

```text
74 00000005                  tuple, 5 elements
  61 00000002 6f6b           atom "ok"
  69 00000002 2d31           integer "-1"
  62 00000002 6869           binary "hi"
  6c 00000001                list, 1 element
    66 3ff8000000000000      float 1.5
  6d 00000002                map, 2 pairs, sorted by encoded key
    62 00000001 61           key "a"
    61 00000003 6e696c       atom nil
    62 00000001 62           key "b"
    61 00000004 74727565     atom true
```

```vector canonical.example
740000000561000000026f6b69000000022d31620000000268696c0000000166
3ff80000000000006d0000000262000000016161000000036e696c6200000001
62610000000474727565
```

## A contract is a name, a shape and a fingerprint

Two peers agree on what may be said through a contract. They never send
it whole; they send its fingerprint, and when the fingerprints differ,
its shape.

### Each message is reduced to a normal form

Every field type is written as a term with its options filled in the
same way, so that two contracts that say the same thing in different
words hash alike:

| Type | Normal form |
|---|---|
| `:string`, `:binary`, `:integer`, `:float`, `:boolean`, `:plain` | `{type, options}` |
| `{:list, t}` | `{:list, t, options}` |
| `{:map_of, k, v}` | `{:map_of, k, v, options}` |
| `{:map, fields}` | `{:map, fields}`, the fields sorted by name |
| `{:tuple, types}` | `{:tuple, types}` |
| `{:one_of, values}` | `{:one_of, values}`, duplicates removed, sorted by canonical bytes |
| `{:optional, t}` | `{:optional, t}` |

`options` is a list of `{atom, integer}` tuples, sorted by key, with
any option equal to its default left out:

| Type | Defaults left out |
|---|---|
| `:string`, `:binary` | `max: 65536` |
| `:integer` | `min: -9223372036854775808`, `max: 9223372036854775807` |
| `:list`, `:map_of` | `max: 1000` |
| `:plain` | `max: 10000` |

So `{:string, max: 16}` is `{:string, [{:max, 16}]}` and `:integer` is
`{:integer, []}`. A message's fields are a list of `{name, type}`
tuples in declared order; a hello's fields are sorted by name.

### Digests make the shape

A digest is the first 16 bytes of SHA-256 of the canonical bytes. The
shape is a map with four binary keys:

| Key | Value |
|---|---|
| `"name"` | the contract's name: the module name without `Elixir.`, or `name:` |
| `"pins"` | digest of the pins, a keyword list sorted by key at every depth (`[]` when none) |
| `"hello"` | digest of `%{client: fields \| nil, server: fields \| nil}` |
| `"messages"` | a map of each message's name, as a binary, to the digest of `%{kind: :call \| :cast, from: :client \| :server \| :either, fields: fields, replies: replies}` |

`replies` is `nil` for a cast, and for a call a map of each reply's
name (an atom) to its fields.

The fingerprint is the first 12 bytes of SHA-256 of the canonical bytes
of the shape, in URL-safe base64 without padding: 16 ASCII characters.
It travels as a 16-byte binary.

### What two contracts share

When the fingerprints are equal, everything is shared. When they
differ, each side sends its shape (as an ETF map) under its proof, and
each decides alone:

1. A different `"name"`: refused, `:wrong_contract`.
2. Different `"pins"`, or a shape without a `"messages"` map: refused,
   `:contract_mismatch`.
3. Otherwise the shared messages are those whose name is in both
   `"messages"` maps with exactly the same digest. None: refused,
   `:contract_mismatch`.

`"hello"` is not compared; each side checks the other's hello against
its own contract. A message that isn't shared is never sent: the caller
is told `{:error, :not_shared}`.

### A tiny contract, worked through

```elixir
defmodule Tiny do
  use Hermetic.Contract, name: "tiny"

  call :echo, [text: {:string, max: 16}],
    from: :client,
    reply: [said: [text: {:string, max: 16}]]

  cast :note, [n: :integer], from: :either
end
```

The canonical bytes `note` is hashed from, that is of
`%{kind: :cast, from: :either, fields: [n: {:integer, []}], replies: nil}`:

```vector tiny.entry.note
6d00000004610000000466726f6d610000000665697468657261000000046b69
6e6461000000046361737461000000066669656c64736c000000017400000002
61000000016e74000000026100000007696e74656765726c0000000061000000
077265706c69657361000000036e696c
```

And `echo`'s:

```vector tiny.entry.echo
6d00000004610000000466726f6d6100000006636c69656e7461000000046b69
6e64610000000463616c6c61000000066669656c64736c000000017400000002
61000000047465787474000000026100000006737472696e676c000000017400
00000261000000036d61786900000002313661000000077265706c6965736d00
0000016100000004736169646c00000001740000000261000000047465787474
000000026100000006737472696e676c00000001740000000261000000036d61
7869000000023136
```

The four digests:

```vector tiny.digest.pins
42bdc9134111965957ab250a630025ea
```

```vector tiny.digest.hello
cae7ead9784ea6ecdbc6c400f3019a57
```

```vector tiny.digest.echo
b317c2c935d13d233d5f65463e095303
```

```vector tiny.digest.note
d254dfb6ccbd9eca47493b82f0f93495
```

The canonical bytes of the shape. Note the key order: `"name"` and
`"pins"` (4 bytes) before `"hello"` (5) before `"messages"` (8):

```vector tiny.shape
6d0000000462000000046e616d65620000000474696e79620000000470696e73
620000001042bdc9134111965957ab250a630025ea620000000568656c6c6f62
00000010cae7ead9784ea6ecdbc6c400f3019a5762000000086d657373616765
736d0000000262000000046563686f6200000010b317c2c935d13d233d5f6546
3e09530362000000046e6f74656200000010d254dfb6ccbd9eca47493b82f0f9
3495
```

And its fingerprint:

```vector tiny.fingerprint
C7o9-pyOVlT4w05K
```

## The handshake proves the server first

### The frames

<!-- frames: handshake -->
| Frame | From | Fields |
|---|---|---|
| `{:hello, revision, name, fingerprint, nonce}` | client | `revision` is `4`; `name` the contract's name; `fingerprint` 0 to 64 bytes; `nonce` 32 random bytes |
| `{:welcome, fingerprint, hello, nonce, proof}` | server | `hello` the ETF bytes of the server's hello; `nonce` 32 random bytes; `proof` label `server` |
| `{:proof, proof, payload}` | client | `proof` label `client`; `payload` the ETF bytes of the client's payload below |
| `{:ready, payload, proof}` | server | `payload` the ETF bytes of the server's payload below; `proof` label `ready` |
| `{:refused, reason}` | server | `reason` an atom (see "Reasons on the wire") |
| `{:refused, :replaced, proof}` | server | `proof` label `refused`: this run of the client was replaced |

Every `proof` is a 32-byte binary, or the atom `nil` when the side has
no secret. The payloads inside `proof` and `ready`:

<!-- payloads -->
| Payload | Inside | Fields |
|---|---|---|
| `{hello, shape, instance, window}` | `:proof` | `hello` the client's hello map; `shape` the client's shape when the fingerprints differ, else `nil`; `instance` 0 to 32 bytes, random for each run of the client (Hermetic sends 16); `window` |
| `{shape, window}` | `:ready` | `shape` the server's shape when the fingerprints differ, else `nil`; `window` |

A `window` is `{max_casts, max_cast_bytes}`: how many casts, and how
many bytes of them, the side that sends it will hold unhandled. Both
are integers, the count 1 to 1,000,000, the bytes 1 to 2^60. Hermetic
sends `{1000, 16777216}` unless configured otherwise. A hello is a map,
`%{}` when the contract describes none.

### The first three frames are read as bytes

Until a side has proven itself, the other side never decodes what it
sends. `hello`, `welcome` and `proof` are matched against a fixed
layout instead, and anything else is refused unread. The layout:

```text
83 68 <arity>                     version, SMALL_TUPLE_EXT, exact arity
then each field, in order:
  atom    77 <len8> <name>        or 76 <len16>, 73 <len8>, 64 <len16>
  int     61 <u8>                 or 62 <i32 BE>
  binary  6d <len32 BE> <bytes>   the length within the field's bounds
  proof   6d <len32 BE> <bytes>   at most 64 bytes, or the atom nil
nothing after the last field
```

So a binary must be `6d`, never a bit string or a list, and a tuple must
be `68`. The client's hello for `Tiny`, with a nonce of 32 bytes of
`0x11`:

```text
83 68 05
  77 05 68656c6c6f                         hello
  61 04                                    4
  6d 00000004 74696e79                     "tiny"
  6d 00000010 43376f392d70794f566c54347730354b   "C7o9-pyOVlT4w05K"
  6d 00000020 1111...11                    nonce, 32 bytes
```

```vector frame.hello
836805770568656c6c6f61046d0000000474696e796d0000001043376f392d70
794f566c54347730354b6d000000201111111111111111111111111111111111
111111111111111111111111111111
```

### The transcript T

Every proof covers the same transcript, the canonical bytes of a
7-tuple:

```text
T = canonical({4, name, client_fingerprint, server_fingerprint,
               client_nonce, server_nonce, binding})
```

`4` is an integer, the rest binaries. `binding` is the TLS exporter, or
empty over TCP. The client's fingerprint and nonce come before the
server's, whichever side computes it.

### Each proof is an HMAC with a label

```text
proof = HMAC-SHA256(secret, "hermetic " || label || 0x00 || u32_be(len(T)) || T || bytes)
```

<!-- macs -->
| Frame | Label | `bytes` | Key |
|---|---|---|---|
| `welcome` | `server` | the server's hello bytes, as in the frame | the server's first secret |
| `proof` | `client` | the payload bytes, as in the frame | the client's secret that checked the welcome |
| `ready` | `ready` | the payload bytes, as in the frame | the server's first secret |
| `{:refused, :replaced, proof}` | `refused` | `replaced` (8 ASCII bytes) | the server's first secret |
| `{:replaced, proof}` | `replaced` | empty | the server's first secret |

The MAC covers the bytes as sent; neither side re-encodes them. A
secret is at least 32 bytes. A side may hold a list of secrets, for
rotation: the server always proves with its first, and the client tries
each of its own against the welcome and uses the one that matched for
everything after.

Without a secret every proof is `nil`, and a side with no secret
accepts any proof. A side with a secret accepts only a 32-byte binary
equal to the one it computes.

### What each side checks, in order

The server:

1. Reads the hello as bytes. Compressed: `:compressed`. A 5-tuple
   starting `:hello` with a revision other than 4: `:handshake`. Any
   other layout: `:not_a_hello`. A name not its own: `:wrong_contract`.
2. Computes T, sends `welcome`.
3. Reads `proof` as bytes. A wrong layout or a proof that doesn't hold:
   `:not_allowed`.
4. Decodes the payload. Compressed: `:compressed`. Not a term: `:not_a_term`. Not a 4-tuple with
   an `instance` of at most 32 bytes and a valid `window`: `:bad_hello`.
5. Decides what is shared. Equal fingerprints and a shape:
   `:bad_hello`. Different fingerprints and no shape:
   `:contract_mismatch`. Otherwise as in "What two contracts share".
6. Checks the client's hello against the contract: `:bad_hello`.
7. Runs its `authenticate:`. Refused, raised or too slow:
   `:not_allowed`.
8. Asks its listener whether this `instance` was already replaced under
   the id `authenticate:` gave: `{:refused, :replaced, proof}`. A
   listener that is stopping: `:closing`.
9. Sends `ready`, with its own window.

The client:

1. Sends `hello`.
2. Reads the answer as bytes: a `welcome`, or `{:refused, atom}`
   (taken as a failed dial; dial again later). Anything else is
   `:not_a_welcome`.
3. Computes T and checks the welcome's proof with each of its secrets.
   None holds: `:server_not_proven`.
4. Decodes the server's hello and checks it against the contract.
5. Runs its own `authenticate:` on the server's hello, if it has one.
6. Sends `proof`, its payload carrying its shape only if the
   fingerprints differ.
7. Reads and decodes the answer. `{:ready, payload, proof}`: checks the
   proof, decodes the payload, checks the window, decides what is
   shared (equal fingerprints need a `nil` shape, different ones a
   shape). `{:refused, :replaced, proof}` with a proof that holds: this
   run stops for good and never dials again; with one that doesn't, or
   bare, it is a failed dial. `{:refused, atom}`: a failed dial.

On any failure the side closes the connection. Only the server sends a
refusal first. Each read waits at most 5 seconds, and the server allows
`handshake_timeout` (10 s) for everything from accepting the connection
to reading `:here`.

| Frame | Who reads it | Decoded |
|---|---|---|
| `hello` | server | never; its fields are used as bytes |
| `welcome` | client | the frame never; the server's hello once the welcome's proof holds |
| `proof` | server | the frame never; the payload once the proof holds |
| `ready`, `refused` | client | the frame at once, the server having proven itself; the `ready` payload once its proof holds |

### `:here` comes first, and the id moves only then

The first frame a client sends after reading `ready` is the bare atom
`:here`, and it sends nothing else first. Until the server reads it,
the connection is arriving: it holds no id, replaces no one, runs
nothing and reads nothing else. On `:here` the server registers the
client's id, and an older connection under that id is told
`{:replaced, proof}` and closed. Any other first frame closes the
connection, as `:not_here`. A client may send calls and casts right
after `:here` without waiting.

## After the handshake: calls, casts and heartbeats

<!-- frames: connection -->
| Frame | From | Fields |
|---|---|---|
| `:here` | client | none; the first frame after `ready`, and only then |
| `{:call, ref, message, left}` | either | `ref` the call's number; `message` a call in the contract; `left` milliseconds its caller still waits, or `nil` |
| `{:cancel, ref}` | either | the caller of `ref` stopped waiting |
| `{:reply, ref, reply}` | either | `reply` one of the call's replies in the contract |
| `{:fail, ref, reason}` | either | `reason` an atom (see "Reasons on the wire") |
| `{:cast, seq, message}` | either | `seq` the cast's number; `message` a cast in the contract |
| `{:ack, seq}` | either | every cast up to `seq` has been handled |
| `{:ping, sent, handled}` | either | `sent` casts this side has sent on this connection; `handled` the highest of the other side's casts it has handled |
| `{:pong, sent, handled}` | either | the answer to a ping, the same fields from the answering side |
| `{:replaced, proof}` | server | another connection took this client's id; `proof` label `replaced` |

Both sides send everything but `:here` and `:replaced`. The contract
says which side may send each message.

### A call carries its number and its deadline

`ref` is an integer, and the numbers a side sends on one connection
only grow. Hermetic numbers from 0 for each peer, and the numbering goes
on across reconnections, so a connection's first call need not be 0.
The receiver runs a number at most once: one not above every number it
has seen on this connection is answered `{:fail, ref, :refused}`.

`left` is what is left of the caller's time, in whole milliseconds,
when the call is sent. Hermetic never sends a call with nothing left.
The receiver stops the handler at `left` or at its own `call_timeout`
(60 s), whichever comes first. It tells the caller `{:fail, ref,
:timeout}` only when its own limit came first; at `left`, the caller
has stopped waiting, and nothing is sent. A call that arrives with `left`
`0` takes its number, isn't run and isn't answered.

Every call gets one `reply` or one `fail`, unless it was cancelled or
ran out its `left`. Replies come in any order. A `reply` or `fail` for a
number the caller no longer waits on is dropped. A caller whose time is
up, or who has gone, sends `{:cancel, ref}`; the receiver stops that
handler and answers nothing. A cancel for a call not running is
ignored.

| The receiver of a call | Answers |
|---|---|
| Runs it, and the handler returns a reply the contract allows | `{:reply, ref, reply}` |
| The handler returns a reply the contract doesn't allow | `{:fail, ref, :bad_reply}` |
| The handler raises, or dies | `{:fail, ref, :raised}` |
| `max_calls` (100) handlers already running | `{:fail, ref, :busy}` |
| It has no router for calls | `{:fail, ref, :no_route}` |
| Not a call in the contract, not from this side, wrong fields, not shared, or a number said again | `{:fail, ref, :refused}` |
| Its own `call_timeout` passed before `left` | `{:fail, ref, :timeout}` |

The caller takes a `reply` that its contract doesn't allow as
`{:error, :bad_reply}`, and a `fail` with a reason not in "Reasons on
the wire" as `{:error, :failed}`.

### Casts are numbered, windowed and acknowledged

On each connection, each way, casts are numbered from 1 and go up by 1.
The receiver takes them only in order: any other number closes the
connection as `:gap`.

Each side said in the handshake how many casts, and how many bytes of
them, it will hold unhandled. A cast's size is the length of its frame:
the length prefix's value, the ETF bytes, not counting the 4 bytes of
the prefix. A sender keeps within the smaller of the other side's window
and its own limits:

| Sender, before a cast of `size` bytes | Then |
|---|---|
| `size` is more than the byte window | never sendable: `{:error, {:invalid, :too_big}}` |
| `sent - acked >= count window`, or `unacked bytes + size > byte window` | not sent: `{:error, :busy}` |
| otherwise | sent as `seq = sent + 1`; its bytes count until acknowledged |

| Receiver, on `{:cast, seq, message}` | Then |
|---|---|
| `seq` is not one more than the last | closes, `:gap` |
| `received - handled >= its count window`, or `held bytes + size > its byte window` | closes, `:overloaded` |
| a cast it may not handle (not in the contract, wrong side or fields, not shared, no router) | takes its number and bytes, skips it, acknowledges it in turn |
| otherwise | handles casts one at a time, in order |

The receiver acknowledges the highest number it has handled, never one
it has only received: `{:ack, n}` covers every cast up to `n`. It sends
one when it has handled every cast received, or when it has handled
half its count window (at least 1) since it last said. Each heartbeat
says it too. The sender drops casts up to `n` and their bytes. An `n`
below one already said, or above the casts sent, closes the connection
as `:bad_ack`.

When the connection ends, the sender still holds every cast not
acknowledged; Hermetic hands them back to the application. A new
connection starts both ways from 1 again.

### A heartbeat says how many casts were sent

Once up, each side sends `{:ping, sent, handled}` every `heartbeat_ms`
(15 s), and answers each ping with `{:pong, sent, handled}`. `sent` is
the number of casts this side has sent on the connection, so it must
come after those casts in the stream. `handled` is the same as an
`{:ack, handled}`.

The receiver of either checks that `sent` equals the casts it has
received, which shows a lost cast even when it was the last one, else
closes as `:gap`; and takes `handled` as an acknowledgement. Any frame
counts as hearing from the other side; nothing heard for `dead_after_ms`
(45 s), checked at each heartbeat, closes the connection. A peer in
another language that answers every ping stays up.

### `:replaced` ends a client for good, under proof

When a newer connection says `:here` under the same id, the server
sends the old one `{:replaced, proof}`, then reads and drops whatever
comes for `linger` (1 s), and closes. A client whose proof holds stops
and never dials again. One whose proof doesn't hold closes the
connection and dials again. A server that is sent `{:replaced, _}`
closes the connection as `:not_an_envelope`.

### What a receiver refuses

| What arrives | What the receiver does |
|---|---|
| A frame over `max_frame_bytes` | closes |
| Bytes that are not one ETF term, a compressed term, or an atom it doesn't know | closes (`:not_a_term`, `:compressed`) |
| Any term not in the table above, a field of the wrong kind (a `ref` that is not an integer, a `left` that is negative or not an integer or `nil`), `:here` again, `{:replaced, _}` sent to a server | closes (`:not_an_envelope`) |
| A cast out of order, a heartbeat whose `sent` is wrong | closes (`:gap`) |
| Casts past the window | closes (`:overloaded`) |
| An acknowledgement out of range | closes (`:bad_ack`) |
| A call it won't run | `{:fail, ref, reason}`, and stays up |
| A cast it won't handle | skipped, numbered and acknowledged, and stays up |
| A `reply` or `fail` for a call no one waits on | dropped |

Closing sends nothing.

## Reasons on the wire

`{:refused, reason}`, before `ready`:

<!-- refused-reasons -->
| Reason | Why |
|---|---|
| `:compressed` | the hello, or the proof's payload, was a compressed term |
| `:handshake` | the hello's revision is not 4 |
| `:not_a_hello` | the first frame is not a hello of the layout above |
| `:wrong_contract` | a different contract name, in the hello or in the shape |
| `:not_allowed` | no proof frame, a proof that doesn't hold, or `authenticate:` refused |
| `:not_a_term` | the proof's payload is not a term |
| `:bad_hello` | the payload, the shape or the client's hello is not what the contract says |
| `:contract_mismatch` | different fingerprints with no shape, different pins, or nothing shared |
| `:replaced` | sent as `{:refused, :replaced, proof}`: this run of the client was replaced under its id |
| `:closing` | the listener is stopping |

A server whose socket fails during the handshake may try to send the
socket's error as the reason (`:timeout`, `:closed`, `:emsgsize`). A
client takes any atom it doesn't know as a failed dial.

`{:fail, ref, reason}`, for a call:

<!-- fail-reasons -->
| Reason | Why |
|---|---|
| `:refused` | the contract doesn't allow the call from this side, or it is not shared, or its number was said before |
| `:busy` | `max_calls` handlers are running (the caller is given `{:error, {:remote, :busy}}`) |
| `:no_route` | the receiver has no router |
| `:raised` | the handler raised or died |
| `:bad_reply` | the handler's reply is not one the contract allows |
| `:timeout` | the receiver's `call_timeout` passed before the caller's deadline |

## Test vectors

All byte strings are hex. Each is checked by `test/wire_doc_test.exs`.

| Vector | Where it comes from |
|---|---|
| `canonical.example` | `Hermetic.Canonical.encode/1` of the worked example |
| `tiny.*` | the `Tiny` contract above, compiled by `use Hermetic.Contract` in the test |
| `frame.hello`, `frame.call`, `frame.cast` | `:erlang.term_to_binary/1`, and the same bytes made and taken by the real handshake and `Hermetic.Peer.Core` |
| `hs.*` | case "tcp, same contract" of `formal/handshake/vectors.json`, recomputed from the formulas above |
| `tls.exporter.*` | a real TLS 1.3 connection through `Hermetic.Transport.TLS` |

`Tiny`'s client calls `{:echo, "hi"}` as its first call, with 5 seconds
left:

```text
83 68 04
  77 04 63616c6c          call
  61 00                   ref 0
  68 02                   {:echo, "hi"}
    77 04 6563686f
    6d 00000002 6869
  62 00001388             left, 5000 ms
```

```vector frame.call
836804770463616c6c6100680277046563686f6d0000000268696200001388
```

On the wire it is preceded by its length, `0000001f`. The first cast,
`{:note, 7}`:

```text
83 68 03
  77 04 63617374          cast
  61 01                   seq 1
  68 02                   {:note, 7}
    77 04 6e6f7465
    61 07
```

```vector frame.cast
8368037704636173746101680277046e6f74656107
```

This cast counts 21 bytes against the byte window.

The handshake, from `formal/handshake/vectors.json`, case "tcp, same
contract": contract name `demo`, both fingerprints 32 bytes of `0x01`,
client nonce 32 bytes of `0x11`, server nonce 32 bytes of `0x22`, an
empty binding, and the secret 32 bytes of `k` (`0x6b`). The bytes each
proof covers are given in the file; the transcript:

```vector hs.transcript
7400000007690000000134620000000464656d6f620000002001010101010101
0101010101010101010101010101010101010101010101010162000000200101
0101010101010101010101010101010101010101010101010101010101016200
0000201111111111111111111111111111111111111111111111111111111111
1111116200000020222222222222222222222222222222222222222222222222
22222222222222226200000000
```

```vector hs.mac.welcome
0465a485f988710b28bc18b5db7bf930a65b0671e5ff08a4aceeb0491af09fa0
```

```vector hs.mac.proof
ce983bfe1619586b7ee3806d57e886ca1cd9175397d3ef5d16128dff2f63feac
```

```vector hs.mac.ready
37c7a0db250354439519123b6f3ea0958fac9212e144a76c3e050c459b9b55ae
```

```vector hs.mac.refused
60dd8ef6afc329715a48056fb000549478cecd7a9e79f23e220d0fa5c166a548
```

```vector hs.mac.replaced
5cd19d02f5d1aeddd18c4a8878a2bc4a211f5e7b550c16590d310145beef57a7
```

The file's second case is the same over TLS, with a binding and
different fingerprints.

## What a second implementation must get right

1. **The canonical map order.** Pairs sort by the encoded key's bytes,
   size before content, so `"pins"` comes before `"hello"`. Integers
   are decimal text, not binary. Get this wrong and every fingerprint
   and every proof differs.
2. **The transcript's order and the MAC's framing.** Client fingerprint,
   server fingerprint, client nonce, server nonce, binding last, on
   both sides. Then `"hermetic "`, the label, one zero byte, T's length
   as 4 bytes, T, and the bytes exactly as they were sent.
3. **The first three frames as exact bytes.** Binaries as `6d`, tuples
   as `68`, integers as `61` or `62`, nothing trailing, a 32-byte nonce,
   a shape only when the fingerprints differ, and no atom the other
   side doesn't know.
4. **The cast window in frame bytes.** A cast's size is its ETF length
   without the 4-byte prefix; numbers start at 1 on every connection;
   acknowledge only what was handled; a ping's `sent` comes after the
   casts it counts.
5. **`:here`, then numbered calls with a deadline.** `:here` first and
   once; call numbers that only grow; `left` in milliseconds or `nil`,
   never negative; answer every ping.

## Where it is in the code

| Part | File |
|---|---|
| Framing and caps | `lib/hermetic/transport.ex`, `lib/hermetic/transport/options.ex` |
| TLS and the exporter | `lib/hermetic/transport/tls.ex` |
| Canonical encoding | `lib/hermetic/canonical.ex` |
| Normal form, shape, fingerprint, shared | `lib/hermetic/contract.ex` |
| Decoding and checking messages | `lib/hermetic/codec.ex` |
| Handshake frames read as bytes | `lib/hermetic/frame.ex` |
| Handshake and proofs | `lib/hermetic/handshake.ex` |
| Frames after the handshake | `lib/hermetic/peer/core.ex` |
| Cast numbering, window, acknowledgements | `lib/hermetic/casts.ex` |
| The handshake's model and vectors | `formal/handshake/` |
