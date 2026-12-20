#!/usr/bin/env python3
"""Version catalog loader, Elastic upgrade-path validator, and Helm values helper.

Zero third-party dependencies (Python stdlib only) so both bash scripts and
tools/console/server.py share one source of truth (config/versions.yaml).
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import re
import sys

SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
VALID_CLUSTERS = ("es01", "es02")


@dataclass(frozen=True)
class VersionCatalog:
    baseline: str
    latest_8_19: str
    versions: tuple[str, ...]
    major_targets_from_latest_8_19: tuple[str, ...] = ()

    @property
    def version_set(self) -> frozenset[str]:
        return frozenset(self.versions)


def parse_semver(version: str) -> tuple[int, int, int]:
    m = SEMVER_RE.fullmatch(version.strip())
    if not m:
        raise ValueError(f"Invalid semantic version: {version!r}")
    return int(m.group(1)), int(m.group(2)), int(m.group(3))


def default_catalog_path() -> Path:
    return Path(__file__).resolve().parents[1] / "config" / "versions.yaml"


def load_catalog(path: Path | None = None) -> VersionCatalog:
    catalog_path = path or default_catalog_path()
    if not catalog_path.is_file():
        raise FileNotFoundError(f"Version catalog not found: {catalog_path}")

    baseline = ""
    latest_8_19 = ""
    versions: list[str] = []
    major_targets_from_latest_8_19: list[str] = []
    list_section: str | None = None

    for raw_line in catalog_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("baseline:"):
            baseline = line.split(":", 1)[1].strip().strip("\"'")
            list_section = None
        elif line.startswith("latest_8_19:"):
            latest_8_19 = line.split(":", 1)[1].strip().strip("\"'")
            list_section = None
        elif line == "versions:":
            list_section = "versions"
        elif line == "major_targets_from_latest_8_19:":
            list_section = "major_targets_from_latest_8_19"
        elif list_section and line.startswith("- "):
            ver = line[2:].strip().strip("\"'")
            if ver:
                parse_semver(ver)
                if list_section == "versions":
                    versions.append(ver)
                elif list_section == "major_targets_from_latest_8_19":
                    major_targets_from_latest_8_19.append(ver)
        else:
            list_section = None

    if not baseline:
        raise ValueError(f"Missing 'baseline' in {catalog_path}")
    parse_semver(baseline)
    if not versions:
        raise ValueError(f"Missing 'versions' list in {catalog_path}")
    if baseline not in versions:
        raise ValueError(f"Baseline {baseline!r} must be included in 'versions'")

    # Derive latest_8_19 automatically if omitted
    if not latest_8_19:
        v819 = [v for v in versions if parse_semver(v)[:2] == (8, 19)]
        if v819:
            latest_8_19 = max(v819, key=parse_semver)

    ordered = tuple(sorted(dict.fromkeys(versions), key=parse_semver))
    ordered_major = tuple(sorted(dict.fromkeys(major_targets_from_latest_8_19), key=parse_semver))
    return VersionCatalog(
        baseline=baseline,
        latest_8_19=latest_8_19,
        versions=ordered,
        major_targets_from_latest_8_19=ordered_major,
    )


def classify_upgrade(
    current: str,
    target: str,
    catalog: VersionCatalog,
    *,
    mode: str = "upgrade",
    require_in_catalog: bool = True,
) -> tuple[bool, str, str]:
    """Validate and classify a version move.

    Returns (is_valid, move_type_or_empty, reason_message).
    move_type is one of 'patch', 'minor', 'major'.
    """
    try:
        cur_t = parse_semver(current)
    except ValueError as exc:
        return False, "", str(exc)
    try:
        tgt_t = parse_semver(target)
    except ValueError as exc:
        return False, "", str(exc)

    if require_in_catalog and target not in catalog.version_set:
        return (
            False,
            "",
            f"Target version {target} is not in config/versions.yaml ({', '.join(catalog.versions)}).",
        )

    if tgt_t == cur_t:
        return False, "", f"Cluster is already running version {current}."

    if tgt_t < cur_t:
        return (
            False,
            "",
            f"Downgrade {current} -> {target} is not supported in place by Elasticsearch. "
            "Use snapshot restore (make rollback-restore) to roll back to an older version.",
        )

    cur_maj, cur_min, _ = cur_t
    tgt_maj, tgt_min, _ = tgt_t

    if tgt_maj == cur_maj:
        if tgt_min == cur_min:
            move_type = "patch"
        else:
            move_type = "minor"
    elif tgt_maj == cur_maj + 1:
        # Elastic docs: upgrading from 8.x to 9.x requires being on the latest 8.19 release first,
        # and targeting a 9.x release built on/after that 8.19 patch (so cluster-state metadata is recognized).
        if cur_maj == 8:
            req = catalog.latest_8_19
            if cur_min != 19 or (req and cur_t < parse_semver(req)):
                return (
                    False,
                    "",
                    f"Major upgrade {current} -> {target} is not allowed: "
                    f"Elastic requires upgrading to the latest 8.19 release ({req}) before moving to 9.x.",
                )
            if (
                catalog.major_targets_from_latest_8_19
                and target not in catalog.major_targets_from_latest_8_19
            ):
                return (
                    False,
                    "",
                    f"Major upgrade {current} -> {target} is not supported: {target} predates {current} "
                    f"and cannot parse newer 8.19 cluster-state metadata (e.g. failure_rollover_on_write). "
                    f"Choose a 9.x release built on or after {current}.",
                )
        move_type = "major"
    else:
        return (
            False,
            "",
            f"Skipping multiple major versions ({current} -> {target}) is not supported.",
        )

    if mode == "patch" and move_type != "patch":
        return (
            False,
            "",
            f"Target {target} from {current} is a {move_type} upgrade, not a patch upgrade. "
            "Use 'make upgrade' / 'make upgrade-gated' for minor or major upgrades.",
        )

    return True, move_type, f"Valid {move_type} upgrade: {current} -> {target}"


def valid_targets(
    current: str,
    catalog: VersionCatalog,
    *,
    mode: str = "upgrade",
) -> list[dict[str, str]]:
    """Return ordered list of valid target versions with their move type."""
    out: list[dict[str, str]] = []
    for ver in catalog.versions:
        ok, move_type, _ = classify_upgrade(current, ver, catalog, mode=mode)
        if ok:
            out.append({"version": ver, "type": move_type})
    return out


def default_target(
    current: str,
    catalog: VersionCatalog,
    *,
    mode: str = "upgrade",
) -> dict[str, str] | None:
    """Choose the sensible default target for `make patch` or `make upgrade`.

    - patch: latest available patch of the current minor.
    - upgrade: first valid minor/major step if available, otherwise latest patch
      (e.g. 8.19.5 must first patch to latest 8.19 before moving to 9.x).
    """
    candidates = valid_targets(current, catalog, mode=mode)
    if not candidates:
        return None
    if mode == "patch":
        return candidates[-1]
    non_patch = [c for c in candidates if c["type"] in ("minor", "major")]
    if non_patch:
        return non_patch[0]
    return candidates[-1]


def format_suggestions(current: str, catalog: VersionCatalog, *, mode: str = "upgrade") -> str:
    opts = valid_targets(current, catalog, mode=mode)
    if not opts and mode == "patch":
        opts = valid_targets(current, catalog, mode="upgrade")
    if not opts:
        return f"No further upgrades available from {current} in config/versions.yaml."
    formatted = ", ".join(f"{o['version']} ({o['type']})" for o in opts)
    return f"Valid next step(s) from {current}: {formatted}"


def read_values_version(values_path: Path, cluster: str = "es01") -> str:
    """Read the effective version for es01 or es02 from charts/eck-stack/values.yaml."""
    if cluster not in VALID_CLUSTERS:
        raise ValueError(f"Unsupported cluster: {cluster!r}")
    section_key = "elasticsearch" if cluster == "es01" else "es02"
    root_version = ""
    section_version = ""
    current_section: str | None = None

    for raw_line in values_path.read_text(encoding="utf-8").splitlines():
        if not raw_line.strip() or raw_line.lstrip().startswith("#"):
            continue
        indent = len(raw_line) - len(raw_line.lstrip(" "))
        stripped = raw_line.strip()
        if indent == 0:
            if stripped.startswith("version:"):
                root_version = stripped.split(":", 1)[1].split("#", 1)[0].strip().strip("\"'")
                current_section = None
            elif stripped.endswith(":"):
                current_section = stripped[:-1].strip()
            else:
                current_section = None
        elif indent == 2 and current_section == section_key and stripped.startswith("version:"):
            section_version = stripped.split(":", 1)[1].split("#", 1)[0].strip().strip("\"'")

    if cluster == "es01":
        return section_version or root_version
    return section_version or root_version


def bump_values_version(
    values_path: Path,
    cluster: str,
    target_version: str,
    *,
    hook_target_cluster: str | None = None,
) -> bool:
    """Update only the selected cluster's version (and optional hook targetCluster) in values.yaml.

    Returns True if the file changed, False otherwise.
    """
    if cluster not in VALID_CLUSTERS:
        raise ValueError(f"Unsupported cluster: {cluster!r}")

    original = values_path.read_text(encoding="utf-8")
    lines = original.splitlines()
    out: list[str] = []
    current_section: str | None = None
    ver_pat = re.compile(r'^([ \t]*version:[ \t]*)(["\']?)[^"\'#\s]+(["\']?)([ \t]*(?:#.*)?)$')
    hook_pat = re.compile(r'^([ \t]*targetCluster:[ \t]*)(["\']?)[^"\'#\s]*(["\']?)([ \t]*(?:#.*)?)$')

    for line in lines:
        stripped = line.strip()
        indent = len(line) - len(line.lstrip(" "))
        if stripped and not stripped.startswith("#") and indent == 0:
            if stripped.endswith(":"):
                current_section = stripped[:-1].strip()
            else:
                current_section = None

        updated = line
        if indent == 0 and stripped.startswith("version:") and cluster == "es01":
            m = ver_pat.match(line)
            if m:
                q1 = m.group(2) or '"'
                q2 = m.group(3) or '"'
                updated = f"{m.group(1)}{q1}{target_version}{q2}{m.group(4)}"
        elif indent == 2 and stripped.startswith("version:"):
            should_update = (
                (cluster == "es01" and current_section in ("elasticsearch", "kibana"))
                or (cluster == "es02" and current_section == "es02")
            )
            if should_update:
                m = ver_pat.match(line)
                if m:
                    q1 = m.group(2) or '"'
                    q2 = m.group(3) or '"'
                    updated = f"{m.group(1)}{q1}{target_version}{q2}{m.group(4)}"
        elif (
            hook_target_cluster is not None
            and indent == 2
            and current_section == "hooks"
            and stripped.startswith("targetCluster:")
        ):
            m = hook_pat.match(line)
            if m:
                q1 = m.group(2) or '"'
                q2 = m.group(3) or '"'
                updated = f"{m.group(1)}{q1}{hook_target_cluster}{q2}{m.group(4)}"
        out.append(updated)

    new_content = "\n".join(out) + ("\n" if original.endswith("\n") else "")
    if new_content != original:
        values_path.write_text(new_content, encoding="utf-8")
        return True
    return False


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Version catalog and Elastic upgrade-path helper")
    parser.add_argument("--catalog", type=Path, default=None, help="Path to config/versions.yaml")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("baseline")
    sub.add_parser("latest-8-19")
    sub.add_parser("list")

    p_valid = sub.add_parser("valid-targets")
    p_valid.add_argument("current")
    p_valid.add_argument("--mode", choices=("upgrade", "patch"), default="upgrade")
    p_valid.add_argument("--json", action="store_true", dest="as_json")

    p_val = sub.add_parser("validate")
    p_val.add_argument("current")
    p_val.add_argument("target")
    p_val.add_argument("--mode", choices=("upgrade", "patch"), default="upgrade")

    p_def = sub.add_parser("default-target")
    p_def.add_argument("current")
    p_def.add_argument("mode", choices=("upgrade", "patch"))

    p_rv = sub.add_parser("values-version")
    p_rv.add_argument("values_file", type=Path)
    p_rv.add_argument("cluster", choices=VALID_CLUSTERS, nargs="?", default="es01")

    p_bv = sub.add_parser("bump-values")
    p_bv.add_argument("values_file", type=Path)
    p_bv.add_argument("cluster", choices=VALID_CLUSTERS)
    p_bv.add_argument("target")
    p_bv.add_argument("--hook-target-cluster", choices=("all", "es01", "es02"), default=None)

    args = parser.parse_args(argv)
    catalog = load_catalog(args.catalog)

    if args.cmd == "baseline":
        print(catalog.baseline)
        return 0
    if args.cmd == "latest-8-19":
        print(catalog.latest_8_19)
        return 0
    if args.cmd == "list":
        for v in catalog.versions:
            print(v)
        return 0
    if args.cmd == "valid-targets":
        targets = valid_targets(args.current, catalog, mode=args.mode)
        if args.as_json:
            print(json.dumps(targets))
        else:
            for item in targets:
                print(f"{item['version']} {item['type']}")
        return 0
    if args.cmd == "validate":
        ok, move_type, msg = classify_upgrade(args.current, args.target, catalog, mode=args.mode)
        if ok:
            print(move_type)
            return 0
        print(f"ERROR: {msg}", file=sys.stderr)
        print(format_suggestions(args.current, catalog, mode=args.mode), file=sys.stderr)
        return 1
    if args.cmd == "default-target":
        picked = default_target(args.current, catalog, mode=args.mode)
        if picked is None:
            print(f"ERROR: No default {args.mode} target available from {args.current}.", file=sys.stderr)
            print(format_suggestions(args.current, catalog, mode="upgrade"), file=sys.stderr)
            return 1
        print(picked["version"])
        return 0
    if args.cmd == "values-version":
        print(read_values_version(args.values_file, args.cluster))
        return 0
    if args.cmd == "bump-values":
        changed = bump_values_version(
            args.values_file,
            args.cluster,
            args.target,
            hook_target_cluster=args.hook_target_cluster,
        )
        print("changed" if changed else "unchanged")
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
