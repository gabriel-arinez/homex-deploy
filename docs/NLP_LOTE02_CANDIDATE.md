# NLP Lote02 candidate handoff — not a deployment

Candidate branches in NLP, backend and frontend are `feat/nlp-final-lote02`.
The backend candidate vendors NLP 0.1.32, wheel SHA-256
`4e40a9b21055eab6c4dc85a805c83298d75ba8ef56397e46a0afe52ffc8f7b58`.
RULES_ONLY identities are `prf04-rules-context-4` and `catalog-0.1.32`.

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

The D04 `private-release-candidate` job is restored for this candidate branch.
It generates its usual synthetic fixtures and runs Whisper Small CPU/int8;
neither the 120 historical audios nor the frozen 38 Lote02 audios are reprocessed.
A green claim requires every required job on the exact candidate commit.

The isolated D04 job checks out backend `3ae5929eb42c6f74b2502d9a728f256012932949` and frontend `40fa5d3eaa8e601f12b261b330b4662643b5e57f`.
These candidate source refs are not production image tags or rollout authorization.

The first restored D04 run exposed an ambiguous pre-existing login locator.
The selected frontend scopes the same visibility assertion to the sidebar; all
real integration tests remain enabled. A complete new run is required.
