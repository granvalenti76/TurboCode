# Foundation Models Utilities compatibility copy

This directory contains Apple’s `foundation-models-utilities` sources from
commit `376ca60e61985369d5067bd3c575bdb6a13f0e1b` (`1.0.0-beta3`). The sources
remain under the Apache License 2.0 included in `LICENSE.txt`.

TurboCode temporarily uses this local package because Xcode 27 beta 5 removed
`Transcript.Segment.custom`, while the upstream package still switches over
that case and therefore does not compile. The compatibility change removes
only that obsolete case from `ChatCompletionsLanguageModel`; the
`@unknown default` branch continues to reject unsupported future segments.

TurboCode also encodes chat-completions request bodies with recursively sorted
JSON object keys. Dynamic profiles may reconstruct equivalent tool schemas
between turns, and canonical bytes prevent that implementation detail from
invalidating provider-side prefix caches such as llama.cpp's KV cache. The
`tools` array is sorted by function name for the same reason. Neither changes
the JSON request semantics; message and tool-call order is left untouched.

Streamed tool-call deltas latch the call `id` and function `name` per index.
Some OpenAI-compatible servers repeat both in every delta; upstream
concatenated them (`call_xcall_x`). The compatibility copy ignores a fragment
identical to the latched value and still joins genuinely split fragments.

Remove this directory and restore the remote Xcode package reference after
Apple publishes an upstream release compatible with Xcode 27 beta 5 or later.
