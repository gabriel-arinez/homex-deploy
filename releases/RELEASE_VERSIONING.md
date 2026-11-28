# HOMEX Release Versioning Policy

## Naming Convention

HOMEX releases follow Semantic Versioning (`MAJOR.MINOR.PATCH[-PRERELEASE]`):

- `0.0.0-d00`: Initial baseline manifest (`status: baseline`).
- `0.7.0-d07-rc2`: D07 production release candidate (`status: candidate`), archived at `releases/history/0.7.0-d07-rc2.yaml`.
- `0.8.0`: Definitive production release integrating NLP `0.1.33` (`RULES_ONLY`, `prf04-rules-context-5`), Whisper Small (`CPU/INT8`), and final backend/frontend UX fixes (`status: released`).

## Immutability & Provenance Rules

1. Local build tags use `d<milestone>-<7char_sha>` (e.g. `d08-9addbce`, `d08-90fa6e4`) for candidate verification.
2. Production releases (`status: released`) MUST reference immutable GHCR OCI digests:
   `ghcr.io/gabriel-arinez/homex-backend:<version>@sha256:<digest>`
   `ghcr.io/gabriel-arinez/homex-frontend-proxy:<version>@sha256:<digest>`
3. Both `org.opencontainers.image.revision` and `org.opencontainers.image.version` OCI labels MUST match `releases/manifest.yaml`.
4. `api`, `worker`, `beat`, `migrate`, `grant-runtime`, and `monitor` MUST use the exact same backend image reference.
