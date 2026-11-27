# NLP Lote02 candidate handoff — not a deployment

Candidate branches in NLP, backend and frontend are `feat/nlp-final-lote02`.
The backend candidate vendors NLP 0.1.31, wheel SHA-256
`54f46a8f80d79ddfe1f0a86930ea8b55c40ea1aa6cf313c5d1e1a33cd1bfbf30`.
RULES_ONLY identities are `prf04-rules-context-3` and `catalog-0.1.31`.

`docker/backend.Dockerfile` copies the selected backend's `pyproject.toml`,
`uv.lock` and `vendor/` and installs with `uv sync --locked`; therefore all three
must come from the same reviewed backend commit. Do not merely replace a wheel
inside a running image. The artifact guard must match the installed module files,
package metadata, version and vendored hash before accepting runtime evidence.

Faster-Whisper Small CPU/int8, model path and transcription parameters are unchanged.
No new model, production dependency, service, database migration or environment
secret is required. Existing image tags/digests and production release manifests
are deliberately unchanged: this branch is a review handoff only.

Before any later promotion, inspect the implementation evidence ZIP, resolve its
pending/failed checks, obtain final audit approval and separate explicit deployment
authorization. Use the project's existing backup/rollback procedure and retain the
previous image and wheel. This work neither executes nor authorizes those steps.
