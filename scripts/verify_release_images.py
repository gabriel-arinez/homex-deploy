#!/usr/bin/env python3
"""Verifica referencias, digests y labels OCI antes de migrar una release."""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess
import sys

MANIFEST = Path("releases/manifest.yaml")


def value(section: str, key: str) -> str:
    current = ""
    for raw in MANIFEST.read_text(encoding="utf-8").splitlines():
        if raw and not raw.startswith(" ") and raw.endswith(":"):
            current = raw[:-1]
        match = re.fullmatch(rf"\s+{re.escape(key)}:\s+(.+)", raw)
        if current == section and match:
            return match.group(1).strip('"')
    raise SystemExit(f"Falta {section}.{key} en manifest")


def source_revision(component: str) -> str:
    lines = MANIFEST.read_text(encoding="utf-8").splitlines()
    inside_sources = False
    inside_component = False
    for raw in lines:
        if raw == "sources:":
            inside_sources = True
            continue
        if inside_sources and raw and not raw.startswith(" "):
            break
        if inside_sources and raw == f"  {component}:":
            inside_component = True
            continue
        if inside_component and re.fullmatch(r"  [a-z].*:", raw):
            break
        if inside_component and (
            match := re.fullmatch(r"    revision:\s+([0-9a-f]{40})", raw)
        ):
            return match.group(1)
    raise SystemExit(f"Falta revisión {component}")


def image_ref(key: str) -> str:
    lines = MANIFEST.read_text(encoding="utf-8").splitlines()
    in_images = False
    for raw in lines:
        if raw == "  images:":
            in_images = True
            continue
        if in_images and not raw.startswith("    "):
            break
        if in_images and (match := re.fullmatch(rf"    {key}:\s+(.+)", raw)):
            return match.group(1).strip('"')
    raise SystemExit(f"Falta imagen {key}")


def build_mode_local_ref(reference: str) -> str:
    if "backend" in reference:
        return os.environ.get(
            "HOMEX_BACKEND_IMAGE_REF",
            f"homex/backend:d08-{source_revision('backend')[:7]}",
        )
    return os.environ.get(
        "HOMEX_FRONTEND_IMAGE_REF",
        f"homex/frontend-proxy:d08-{source_revision('frontend')[:7]}",
    )


def inspect(reference: str) -> dict:
    build_mode = os.environ.get("HOMEX_RELEASE_IMAGE_BUILD_MODE") == "1"
    local_ref = build_mode_local_ref(reference) if build_mode else reference
    try:
        payload = subprocess.check_output(
            ["docker", "image", "inspect", local_ref], text=True
        )
    except subprocess.CalledProcessError as exc:
        raise SystemExit(f"Imagen local ausente: {local_ref}") from exc
    data = json.loads(payload)[0]
    if not build_mode and "@sha256:" in reference:
        repositorio, digest = reference.split("@", 1)
        repositorio = repositorio.rsplit(":", 1)[0]
        referencia_canonica = f"{repositorio}@{digest}"
        if referencia_canonica not in data.get("RepoDigests", []):
            raise SystemExit(f"Digest OCI no coincide con imagen local: {reference}")
    return data


def verify_compose(refs: dict[str, str]) -> None:
    if len(sys.argv) == 1:
        env_file = os.environ.get("HOMEX_ENV_FILE", ".env.production")
        if not Path(env_file).exists():
            if os.environ.get("HOMEX_REQUIRE_COMPOSE_MATCH") == "1":
                raise SystemExit(
                    f"Falta archivo de entorno para validar Compose: {env_file}"
                )
            return
        compose_files = os.environ.get(
            "HOMEX_COMPOSE_FILES", "-f docker-compose.yml -f compose.production.yml"
        ).split()
        command = [
            "docker",
            "compose",
            *compose_files,
            "--env-file",
            env_file,
            "--profile",
            "operations",
            "--profile",
            "observability",
            "config",
            "--format",
            "json",
        ]
        services = json.loads(subprocess.check_output(command, text=True))["services"]
    else:
        if len(sys.argv) != 3 or sys.argv[1] != "--compose-json":
            raise SystemExit("Uso: verify_release_images.py [--compose-json archivo]")
        services = json.loads(Path(sys.argv[2]).read_text())["services"]
    checks = [
        ("api", refs["api"]),
        ("worker", refs["worker"]),
        ("frontend-proxy", refs["frontend"]),
    ]
    for backend_svc in ("beat", "migrate", "grant-runtime", "monitor"):
        if backend_svc in services:
            checks.append((backend_svc, refs["api"]))
    for name, expected in checks:
        actual = services[name]["image"]
        if actual != expected:
            raise SystemExit(
                f"Compose {name} utiliza {actual}, manifiesto exige {expected}"
            )


def main() -> None:
    status = value("release", "status")
    release_version = value("release", "version")
    if not release_version or "pending" in release_version or "latest" in release_version:
        raise SystemExit(f"Versión de release inválida: {release_version}")
    refs = {
        "api": image_ref("api"),
        "worker": image_ref("worker"),
        "frontend": image_ref("frontend_proxy"),
    }
    build_mode = os.environ.get("HOMEX_RELEASE_IMAGE_BUILD_MODE") == "1"
    precheck = os.environ.get("HOMEX_RELEASE_IMAGE_PRECHECK") == "1"

    if build_mode and precheck:
        raise SystemExit("Precheck incompatible con modo de construcción CI")

    if not build_mode:
        verify_compose(refs)

    if precheck:
        expected_pattern = (
            r"ghcr\.io/gabriel-arinez/homex-[a-z-]+:"
            + re.escape(release_version)
            + r"@sha256:[0-9a-f]{64}"
        )
        for name, reference in refs.items():
            if not re.fullmatch(expected_pattern, reference):
                raise SystemExit(
                    f"Imagen {name} sin referencia GHCR inmutable para {release_version}: {reference}"
                )

        print("release-image-precheck-ok")
        return

    if refs["api"] != refs["worker"]:
        raise SystemExit("API y worker deben compartir la imagen backend")
    backend = inspect(refs["api"])
    frontend = inspect(refs["frontend"])
    expected = {
        "backend": source_revision("backend"),
        "frontend": source_revision("frontend"),
    }
    for name, data, revision in (
        ("backend", backend, expected["backend"]),
        ("frontend", frontend, expected["frontend"]),
    ):
        labels = data.get("Config", {}).get("Labels", {})
        actual_rev = labels.get("org.opencontainers.image.revision")
        if actual_rev != revision:
            raise SystemExit(
                f"Label OCI revision {name} inválido: expected={revision} actual={actual_rev}"
            )
        actual_ver = labels.get("org.opencontainers.image.version")
        if actual_ver != release_version:
            raise SystemExit(
                f"Label OCI version {name} inválido: expected={release_version} actual={actual_ver}"
            )
    if status == "released" and any("@sha256:" not in ref for ref in refs.values()):
        raise SystemExit("Una release released exige digests OCI")
    evidence = {
        "schema_version": "1.0",
        "release_version": release_version,
        "release_status": status,
        "images": {
            "backend": {
                "reference": refs["api"],
                "image_id": backend["Id"],
                "revision": expected["backend"],
            },
            "frontend": {
                "reference": refs["frontend"],
                "image_id": frontend["Id"],
                "revision": expected["frontend"],
            },
        },
    }
    output = os.environ.get("HOMEX_RELEASE_IMAGE_EVIDENCE")
    if output:
        path = Path(output)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")
    print("release-images-ok")


if __name__ == "__main__":
    main()
