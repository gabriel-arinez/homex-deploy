# NLP Lote02 candidate handoff — not a deployment

Candidate branches in NLP, backend and frontend are `feat/nlp-final-lote02`.
The backend candidate vendors NLP 0.1.31, wheel SHA-256
`f758092f002f0a77e15719adf65fd49104493287d40ff7e0116e1fdb6b4899b3`.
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

The D04 `private-release-candidate` CI job generates speech and runs real ASR.
It is intentionally skipped only on this frozen-text candidate branch (push and
PR head). Other configuration, build, recovery, resilience and security jobs are
unchanged. No workflow-wide skip or production release action is introduced.
