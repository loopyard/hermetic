---
name: writing
description: Write or edit Hermetic's README and docs/ so they respect the reader's time. Use for any change to README.md, docs/*.md, moduledocs or error messages.
---

# Writing about Hermetic

Two readers. One is among the best Elixir engineers alive and will stop at
the first vague sentence. The other knows the field a little and wants to
know what problem this solves. The same page has to work for both.

## Rules

- **The headers alone tell the story.** Someone who reads only the headers
  should come away knowing what Hermetic is, what it does and what it
  doesn't. "A call tells you whether it left", not "Call semantics".
- **Show, don't tell.** Code that runs, a diagram, or a table, then one or
  two sentences. A paragraph that describes code should be the code.
- **Tell it as a story.** The example goes in order: the contract both
  sides agree on, what headquarters does, what each shop does, what happens
  when the Wi-Fi drops. Each block says who is doing it and why.
- **Say who.** Not "we wanted". Name the thing: Loopyard's server, the
  machine agents that dial in, the flaky link between them.
- **Plain words.** If a sentence needs the reader to already know the
  design, rewrite it. "A cast to a peer that is down is gone" means nothing;
  "If the connection is down when you cast, the message is handed back to
  you. Hermetic does not send it again later" does.
- **No slogans and no filler.** "A peer is one process." as a paragraph is
  filler. Cut it or say what follows from it.
- **Comparisons use one format.** Each alternative gets its own header,
  what it is good at, then **Why not:** in a sentence or two.
- **Operations go in `docs/`.** Certificates, rotation, limits and logging
  live in `docs/operations.md`, linked from the README.

## Claims

- Every code block in the README is run before it is committed. Paste what
  it actually returned.
- A guarantee is "proved" only if a law or model that is tied to the code
  covers it; otherwise it is "tested". See the `proofs` skill.
- Don't call it clustering, and don't call it RPC. It is two Elixir
  applications talking through a contract.
- Don't imply an outside security review. There hasn't been one.
- Status says what is true today: what has run in production and what has
  not.

## Error messages

An error message is documentation someone reads at the worst moment. It
says what was wrong, what was expected, and the nearest right thing:
"unknown option :max_peer, did you mean :max_peers?".
