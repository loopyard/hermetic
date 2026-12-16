# Limits

Hermetic sends messages, not files. Every message is built whole in memory on the side that sends it and decoded whole on the side that takes it. Nothing is streamed to disk, and nothing is unbounded. This page lists every bound, what happens at it, and what to do instead when a message would be bigger.

## How big a message can be

`max_frame_bytes:` bounds one message, encoded: 1 MB by default. Each side says its own in the handshake, and a message bigger than the other side's is refused in your own process before anything is sent:

```elixir
Hermetic.call(hq, {:upload, huge})
#=> {:error, {:invalid, :too_big}}
```

A peer that sends a bigger frame anyway is not trusted further: the connection is closed. The length on the wire is 32 bits, so no setting goes past 4 GB, and nothing near that is sensible.

You can raise it. Loopyard runs with 96 MB. Since a message over 64 KB goes in 64 KB parts, a big one no longer holds up the small calls, pings and acknowledgements behind it. But it still costs memory: the sender holds the term and its encoding, the receiver holds the bytes and then the decoded term, so a 96 MB message is a few hundred MB across the two machines while it is in flight.

## What to do with something bigger

Send a reference, not the thing. A URL, a path on shared storage, or an object key, in a message; the other side fetches it with a client made for that, which streams, resumes and caches.

For bytes only the two sides have, open a socket for them. A call asks for it, the answer says where to connect and with what one-time token, and the data goes over its own TCP (or TLS) connection, at the speed of the network, without passing through either side's Hermetic connection or its limits:

```elixir
# The side with the file
def handle_call({:fetch, name}, _peer) do
  {:ok, port, token} = MyApp.Files.offer(name)   # listens, accepts once, checks the token, sends the file
  {:ready, port, token}
end

# The side that wants it
{:ok, {:ready, port, token}} = Hermetic.call(hq, {:fetch, "report.pdf"})
MyApp.Files.receive(host, port, token, "/tmp/report.pdf")
```

Streaming the data of an IO through Hermetic itself (never the handle, only its bytes, in bounded parts) is issue [#84](https://github.com/loopyard/hermetic/issues/84). Until it exists, and probably after, a socket of its own is the better tool for files.

## Practical sizes

Measured on a loaded laptop over loopback TCP, so treat them as rough:

| Message | What to expect |
|---|---|
| Small (a few hundred bytes) | about 0.1–0.5 ms a call, 15–30 thousand calls a second with many callers, 90–170 thousand casts a second |
| About 1 MB | tens a second; about 40 a second with 8 callers |
| 10–96 MB | works, if `max_frame_bytes` allows it; seconds each on a slow link, and memory for each in flight |
| Bigger | refused; send a reference or open a socket |

## Every bound

Per connection unless it says otherwise. "Busy" means `{:error, :busy}` on this side, or `{:error, {:remote, :busy}}` when the other side turned it away: in both cases the handler did not run.

| Option | Default | At the bound |
|---|---|---|
| `max_frame_bytes` | 1 MB | a bigger message is refused before it is sent (`{:invalid, :too_big}`); a bigger frame from the other side closes the connection |
| `max_hello_bytes` | 64 KB | the largest frame before the handshake is done; a bigger one closes it |
| `max_calls` | 100 | calls from the other side handled at once; past it, busy |
| `max_call_bytes` | 16 MB, or `max_frame_bytes` if more | bytes of calls being handled at once; past it, busy |
| `max_waiting` | 10,000 | your calls and `sync/2`s waiting for answers; past it, busy |
| `max_casts` | 1,000 | casts sent and not yet handled by the other side; past it, `cast/3` says busy |
| `max_cast_bytes` | 16 MB, or `max_frame_bytes` if more | the same, in bytes; a peer that goes past twice it is closed as `:overloaded` |
| `max_send_queue_bytes` | 8 MB, or `max_frame_bytes` if more | bytes waiting to be written; past it, busy |
| `max_listener_bytes` | 1 GB, or `max_call_bytes` + `max_cast_bytes` if more | across a listener: calls being handled and casts not yet handled, from every connection; a call past it is busy, a cast past it closes its connection as `:overloaded` |
| `max_peers` | 1,000 | connections a listener holds; one more is turned away |
| `max_peers_per_address` | `max_peers` | connections from one address |
| `max_handshakes` | 100 | handshakes in progress at once on a listener |
| `handshake_timeout` | 10 s | a handshake not done by then is closed |
| `call_handler_timeout` | 60 s | a call handler still running is stopped, and its caller told |
| `cast_handler_timeout` | 60 s | a cast handler still running ends the connection as `:stuck` |
| `heartbeat_ms` / `dead_after_ms` | 15 s / 45 s | a connection that hears nothing, not even part of a frame, for `dead_after_ms` is closed |
| `send_timeout` | `dead_after_ms` | a write the other side won't read is given up on, and the connection closed |
| Messages in parts | 64 at once each way | 64 KB parts; more than 64 big messages arriving at once closes the connection |
| Nesting | 16 deep | a message nested deeper is refused as not plain data |

A decoded message can be bigger than its bytes: at most about 16 times, for a list of empty lists. Compressed frames are refused. [operations.md](operations.md) adds these up into what one connection and one listener can be made to hold, and how to size them for a machine.
