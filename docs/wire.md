# The wire, byte by byte

This page is for someone writing a second Hermetic peer, in Elixir or
in another language, without reading Hermetic's code. It describes
handshake revision 5. Every byte string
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
  page or that the application on the other side is known to use.

## A connection, start to end

```text
client                                              server
  |  TLS 1.3 handshake (transport :ssl)               |
  |-- {:hello, 5, protocol, versions, nonce} -------->|  read as bytes; picks a version
  |<- {:welcome, version, versions, hello, nonce, proof}  or {:refused, reason}
  |   check proof and the pick; only then decode the server's hello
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
closes the connection. During the handshake the only things of any
size are the two hellos, so each must fit under `max_hello_bytes`.

What else closes a connection: there is no goodbye frame. A peer just
closes the socket. It does so on a frame it refuses (see "What a
receiver refuses"), on nothing heard for `dead_after_ms`, on a write that
can't finish in `send_timeout`, and when a cast handler runs past
`cast_timeout`. Bytes of a frame still arriving count as heard, and a
frame is written 64 KB at a time with `send_timeout` for each, so a big
frame on a slow link does neither. That is how each side reads and
writes the frames; the bytes on the wire are the same.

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

By custom a message is its name, an atom, or a tuple that starts with
it: `{:echo, "hi"}`, `:refused`. Hermetic itself only asks that it is
plain data (see "What may be said").

## The canonical encoding is Hermetic's own

Proofs hash a term, the transcript, and both sides must get the same
bytes on any OTP release, so it is hashed in an encoding of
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

## A protocol is a name and the versions each side speaks

Two applications agree on what they say to each other outside Hermetic:
in their code. What Hermetic carries of that agreement is two things.

The **name** is a string of 1 to 255 bytes, such as `"tiny"`. Both
sides give the same one; a server refuses a client that names another.

The **versions** are the versions of the protocol a side speaks:
positive integers, each at most 2,147,483,647, at most 32 of them. What
a version means is the applications' business. On the wire a list of
versions is one binary: each version as 4 bytes, big-endian, unsigned,
the smallest first, each bigger than the one before. So `[1, 2]` is

```vector versions.example
0000000100000002
```

A list that is empty, longer than 32, not a multiple of 4 bytes, not
ascending, or that holds a `0` or a version over the maximum is not a
list of versions, and the frame that carries it is refused.

The client says its versions in `hello`. The server picks the highest
one that is in both lists and says it, with its own list, in `welcome`.
With none in common it refuses, `:no_common_version`. The client works
the pick out again from the two lists and refuses a welcome that says
anything else. Both lists and the pick are in the transcript T, so
under a secret no one between the two can change them.

## What may be said: plain data

A message, a reply and a hello are plain data, and nothing else is
taken or sent:

| Plain | Not plain |
|---|---|
| binaries, integers, floats, atoms | bit strings that are not whole bytes |
| proper lists, tuples, maps of plain data | improper lists |
| at most 16 levels of lists, tuples and maps inside one another | process ids, ports, references, functions |
| | a map with the key `:__struct__` and an atom under it (an Elixir struct) |

A hello is, besides, a map. Nothing else about a message is checked:
which messages exist, what their fields are and how big each may be is
for the application that receives them, clause by clause. How big a
message may be in all is the frame's cap.

A receiver that has no clause for a message it was sent says so: see
`:not_understood` under "A call carries its number and its deadline".

## The handshake proves the server first

### The frames

<!-- frames: handshake -->
| Frame | From | Fields |
|---|---|---|
| `{:hello, revision, protocol, versions, nonce}` | client | `revision` is `5`; `protocol` the protocol's name, 1 to 255 bytes; `versions` the client's versions, 4 to 128 bytes; `nonce` 32 random bytes |
| `{:welcome, version, versions, hello, nonce, proof}` | server | `version` the one picked, an integer; `versions` the server's versions, 4 to 128 bytes; `hello` the ETF bytes of the server's hello; `nonce` 32 random bytes; `proof` label `server` |
| `{:proof, proof, payload}` | client | `proof` label `client`; `payload` the ETF bytes of the client's payload below |
| `{:ready, payload, proof}` | server | `payload` the ETF bytes of the server's payload below; `proof` label `ready` |
| `{:refused, reason}` | server | `reason` an atom (see "Reasons on the wire") |
| `{:refused, :replaced, proof}` | server | `proof` label `refused`: this run of the client was replaced |

Every `proof` is a 32-byte binary, or the atom `nil` when the side has
no secret. The payloads inside `proof` and `ready`:

<!-- payloads -->
| Payload | Inside | Fields |
|---|---|---|
| `{hello, instance, window}` | `:proof` | `hello` the client's hello map; `instance` 0 to 32 bytes, random for each run of the client (Hermetic sends 16); `window` |
| `{max_casts, max_cast_bytes}` | `:ready` | the server's `window`, and nothing else |

A `window` is `{max_casts, max_cast_bytes}`: how many casts, and how
many bytes of them, the side that sends it will hold unhandled. Both
are integers, the count 1 to 1,000,000, the bytes 1 to 2^60. Hermetic
sends `{1000, 16777216}` unless configured otherwise. A hello is a map
of plain data, `%{}` when a side has nothing to say.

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
be `68`. The hello of a client that speaks versions 1 and 2 of `"tiny"`,
with a nonce of 32 bytes of `0x11`:

```text
83 68 05
  77 05 68656c6c6f                         hello
  61 05                                    5
  6d 00000004 74696e79                     "tiny"
  6d 00000008 00000001 00000002            versions 1 and 2
  6d 00000020 1111...11                    nonce, 32 bytes
```

```vector frame.hello
836805770568656c6c6f61056d0000000474696e796d00000008000000010000
00026d0000002011111111111111111111111111111111111111111111111111
11111111111111
```

The welcome's `version` is read as an `int` of that layout, which is
why a version is at most 2,147,483,647.

### The transcript T

Every proof covers the same transcript, the canonical bytes of an
8-tuple:

```text
T = canonical({5, protocol, client_versions, server_versions, version,
               client_nonce, server_nonce, binding})
```

`5` and `version` are integers. The two lists of versions are lists of
integers, as each side said them (not the packed bytes). The rest are
binaries. `binding` is the TLS exporter, or empty over TCP. The client's
versions and nonce come before the server's, whichever side computes
it.

Because the lists and the pick are in T, a proof made over one choice
of versions holds for no other: someone in the middle who takes the
newest version out of the client's hello, or rewrites the server's
pick, makes the two sides compute different transcripts, and the next
proof fails. Without a secret there are no proofs, and only the link
(TLS) keeps the versions as they were sent.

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

1. Reads the hello as bytes. Compressed: `:compressed`. A tuple of 2
   to 8 elements starting `:hello` and a revision other than 5, whatever
   follows: `:handshake`. Any other layout, or versions that are not a list of
   versions: `:not_a_hello`. A name not its own: `:wrong_protocol`.
2. Picks the highest version in both lists. None:
   `:no_common_version`.
3. Computes T, sends `welcome`.
4. Reads `proof` as bytes. A wrong layout or a proof that doesn't hold:
   `:not_allowed`.
5. Decodes the payload. Compressed: `:compressed`. Not a term: `:not_a_term`. Not a 3-tuple with
   an `instance` of at most 32 bytes and a valid `window`: `:bad_hello`.
6. Checks the client's hello is a map of plain data: `:bad_hello`.
7. Runs its `authenticate:`. Refused, raised or too slow:
   `:not_allowed`.
8. Asks its listener whether this `instance` was already replaced under
   the id `authenticate:` gave: `{:refused, :replaced, proof}`. A
   listener that is stopping: `:closing`.
9. Sends `ready`, with its own window.

The client:

1. Sends `hello`.
2. Reads the answer as bytes: a `welcome`, or `{:refused, atom}`
   (taken as a failed dial; dial again later). Anything else, or
   versions that are not a list of versions, is `:not_a_welcome`.
3. Computes T and checks the welcome's proof with each of its secrets.
   None holds: `:server_not_proven`.
4. Checks `version` is the highest version in its own list and the
   server's: `:wrong_version`.
5. Decodes the server's hello and checks it is a map of plain data.
6. Runs its own `authenticate:` on the server's hello, if it has one.
7. Sends `proof`.
8. Reads and decodes the answer. `{:ready, payload, proof}`: checks the
   proof, decodes the payload, checks the window.
   `{:refused, :replaced, proof}` with a proof that holds: this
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
| `{:call, ref, message, left}` | either | `ref` the call's number; `message` plain data; `left` milliseconds its caller still waits, or `nil` |
| `{:cancel, ref}` | either | the caller of `ref` stopped waiting |
| `{:reply, ref, reply}` | either | `reply` plain data |
| `{:fail, ref, reason}` | either | `reason` an atom (see "Reasons on the wire") |
| `{:cast, seq, message}` | either | `seq` the cast's number; `message` plain data |
| `{:ack, seq}` | either | every cast up to `seq` has been handled |
| `{:ping, sent, handled}` | either | `sent` casts this side has sent on this connection; `handled` the highest of the other side's casts it has handled |
| `{:pong, sent, handled}` | either | the answer to a ping, the same fields from the answering side |
| `{:replaced, proof}` | server | another connection took this client's id; `proof` label `replaced` |

Both sides send everything but `:here` and `:replaced`. Which messages
a side understands is its application's business: one it has no clause
for is answered `:not_understood`.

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
| Runs it, and the handler returns plain data | `{:reply, ref, reply}` |
| The handler returns something that is not plain data | `{:fail, ref, :bad_reply}` |
| The handler raises, or dies | `{:fail, ref, :raised}` |
| `max_calls` (100) handlers already running | `{:fail, ref, :busy}` |
| No clause of its handler matches the message, or it has no handler | `{:fail, ref, :not_understood}` |
| The message is not plain data, or its number was said before | `{:fail, ref, :refused}` |
| Its own `call_timeout` passed before `left` | `{:fail, ref, :timeout}` |

`:not_understood` is how two sides at different versions of an
application find out what the other lacks: the call was not run, the
connection stays up, and the caller is told `{:error, :not_understood}`.

The caller takes a `reply` that is not plain data as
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
| a cast it won't handle (not plain data, no clause of its handler matches it, no handler) | takes its number and bytes, drops it, acknowledges it in turn |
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
| `:handshake` | the hello's revision is not 5 |
| `:not_a_hello` | the first frame is not a hello of the layout above, or its versions are not a list of versions |
| `:wrong_protocol` | the hello names another protocol |
| `:no_common_version` | no version is in both the client's list and the server's |
| `:not_allowed` | no proof frame, a proof that doesn't hold, or `authenticate:` refused |
| `:not_a_term` | the proof's payload is not a term |
| `:bad_hello` | the payload is not `{hello, instance, window}`, or the client's hello is not a map of plain data |
| `:replaced` | sent as `{:refused, :replaced, proof}`: this run of the client was replaced under its id |
| `:closing` | the listener is stopping |

A server whose socket fails during the handshake may try to send the
socket's error as the reason (`:timeout`, `:closed`, `:emsgsize`). A
client takes any atom it doesn't know as a failed dial.

`{:fail, ref, reason}`, for a call:

<!-- fail-reasons -->
| Reason | Why |
|---|---|
| `:refused` | the message is not plain data, or its number was said before |
| `:busy` | `max_calls` handlers are running (the caller is given `{:error, {:remote, :busy}}`) |
| `:not_understood` | no clause of the receiver's handler matches the message, or it has no handler |
| `:raised` | the handler raised or died |
| `:bad_reply` | the handler's reply is not plain data |
| `:timeout` | the receiver's `call_timeout` passed before the caller's deadline |

## Test vectors

All byte strings are hex. Each is checked by `test/wire_doc_test.exs`.

| Vector | Where it comes from |
|---|---|
| `canonical.example` | `Hermetic.Canonical.encode/1` of the worked example |
| `versions.example` | what the real client sends for `versions: [1, 2]` |
| `frame.hello`, `frame.call`, `frame.cast` | `:erlang.term_to_binary/1`, and the same bytes made and taken by the real handshake and `Hermetic.Peer.Core` |
| `hs.*` | case "tcp, one version" of `formal/handshake/vectors.json`, recomputed from the formulas above |
| `tls.exporter.*` | a real TLS 1.3 connection through `Hermetic.Transport.TLS` |

A client calls `{:echo, "hi"}` as its first call, with 5 seconds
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

The handshake, from `formal/handshake/vectors.json`, case "tcp, one
version": protocol `demo`, both sides speaking version `1` alone, so
the pick is `1`; client nonce 32 bytes of `0x11`, server nonce 32 bytes
of `0x22`, an empty binding, and the secret 32 bytes of `k` (`0x6b`).
The bytes each proof covers are given in the file; the transcript:

```vector hs.transcript
7400000008690000000135620000000464656d6f6c000000016900000001316c
0000000169000000013169000000013162000000201111111111111111111111
1111111111111111111111111111111111111111116200000020222222222222
22222222222222222222222222222222222222222222222222226200000000
```

```vector hs.mac.welcome
90ae33416df39e76c7a193e89c96ea3a0140be8b92c28b781b31ca1a64c49eae
```

```vector hs.mac.proof
b61937f0ef5d8bac3037e05c0c91ccc20e7e3ccda995cb6efb60ec608bb9d853
```

```vector hs.mac.ready
82738bfedb791f6265d2afdcbcddda149eef7da2703a8f7c5056b61658f08ab3
```

```vector hs.mac.refused
385cd1fccc2a486edea01e3d5a3d35cd149988f8e0919462ce18e2ad83201b9f
```

```vector hs.mac.replaced
60395dc18448380d03c02d973576caacd49693e3b4cfd36e734b2157b4c6f7ed
```

The file's second case is the same over TLS, with a binding, a client
that speaks versions 1, 2 and 3 and a server that speaks 2, 3 and 4:
the pick is 3.

## What a second implementation must get right

1. **The canonical encoding.** Integers are decimal text, not binary,
   and a list of versions is a canonical list of integers, not the
   packed bytes that travel. Get this wrong and every proof differs.
2. **The transcript's order and the MAC's framing.** Revision, name,
   client versions, server versions, the pick, client nonce, server
   nonce, binding last, on both sides. Then `"hermetic "`, the label,
   one zero byte, T's length as 4 bytes, T, and the bytes exactly as
   they were sent.
3. **The first three frames as exact bytes.** Binaries as `6d`, tuples
   as `68`, integers as `61` or `62`, nothing trailing, a 32-byte nonce,
   versions packed 4 bytes each and ascending, and no atom the other
   side doesn't know.
4. **The pick, checked on both sides.** The server picks the highest
   version in both lists; the client works it out again and refuses any
   other.
5. **The cast window in frame bytes.** A cast's size is its ETF length
   without the 4-byte prefix; numbers start at 1 on every connection;
   acknowledge only what was handled; a ping's `sent` comes after the
   casts it counts.
6. **`:here`, then numbered calls with a deadline.** `:here` first and
   once; call numbers that only grow; `left` in milliseconds or `nil`,
   never negative; answer every ping.

## Where it is in the code

| Part | File |
|---|---|
| Framing and caps | `lib/hermetic/transport.ex`, `lib/hermetic/transport/options.ex` |
| TLS and the exporter | `lib/hermetic/transport/tls.ex` |
| Canonical encoding | `lib/hermetic/canonical.ex` |
| Decoding, and what is plain data | `lib/hermetic/codec.ex` |
| What a side does with a message | `lib/hermetic/handler.ex` |
| Handshake frames read as bytes | `lib/hermetic/frame.ex` |
| Handshake and proofs | `lib/hermetic/handshake.ex` |
| Frames after the handshake | `lib/hermetic/peer/core.ex` |
| Cast numbering, window, acknowledgements | `lib/hermetic/casts.ex` |
| The handshake's model and vectors | `formal/handshake/` |
