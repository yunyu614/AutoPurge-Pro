#!/usr/bin/env python3
"""Static linter for AutoPurge Pro cleaning rules and default list templates."""
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
ERRORS = []


def err(msg: str) -> None:
    ERRORS.append(msg)


def lint_deep_rules() -> None:
    path = ROOT / "source/engine/rules/deep_paths.conf"
    valid_scopes = ("ce:", "de:", "ext:", "sys:")
    valid_tiers = {"basic", "deep", "special", "list"}
    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        cols = line.split("|")
        if len(cols) < 3 or len(cols) > 5:
            err(f"{path.name}:{lineno}: expected 3..5 '|'-separated columns, got {len(cols)}: {line}")
            continue
        target, tier, _cat = cols[0], cols[1], cols[2]
        opts = cols[4] if len(cols) == 5 else ""
        if not target.startswith(valid_scopes):
            err(f"{path.name}:{lineno}: invalid scope in '{target}'")
        if tier not in valid_tiers:
            err(f"{path.name}:{lineno}: invalid tier '{tier}'")
        if target in ("ce:files/upgrade", "ce:files/update"):
            err(f"{path.name}:{lineno}: overly broad upgrade/update dir rule without *.apk")
        if opts:
            for opt in opts.split(","):
                if opt in ("remove", "running=ok", "cost=high"):
                    continue
                if opt.startswith("age=") and opt[4:].isdigit():
                    continue
                if opt.startswith("pkg=") and "." in opt[4:]:
                    continue
                err(f"{path.name}:{lineno}: unknown or malformed option '{opt}'")
            if "running=ok" in opts.split(",") and (
                "pangle" in target.lower() or "Service Worker" in target
            ):
                err(f"{path.name}:{lineno}: unsafe running=ok on '{target}'")


def lint_system_rules() -> None:
    path = ROOT / "source/engine/rules/system_paths.conf"
    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith("["):
            continue
        cols = line.split("|")
        if len(cols) < 3:
            err(f"{path.name}:{lineno}: malformed system rule: {line}")
            continue
        target, risk = cols[0], cols[1]
        if target in ("/cache", "/data/log") and risk in ("L1", "L2"):
            err(f"{path.name}:{lineno}: forbidden root '{target}' cannot be {risk}")


def lint_default_lists() -> None:
    forbidden_substrings = (
        "/code_cache/",
        "chatraw",
        "QQfile_recv/nt_data",
        "/databases/",
        "app_database",
        "rough_draft",
        "/data/media/0/documents",
        "/data/media/0/storage",
    )
    for rel in (
        "source/Configuration_File/名单配置/黑名单.conf",
        "source/Configuration_File/名单配置/MT.conf",
    ):
        path = ROOT / rel
        for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if "#" in line:
                err(f"{path.name}:{lineno}: stray '#' inside rule line: {line}")
            if not line.startswith("/"):
                err(f"{path.name}:{lineno}: rule must be absolute path: {line}")
            low = line.lower()
            for bad in forbidden_substrings:
                if bad.lower() in low:
                    err(f"{path.name}:{lineno}: dangerous default rule contains '{bad}': {line}")


def main() -> int:
    lint_deep_rules()
    lint_system_rules()
    lint_default_lists()
    if ERRORS:
        for e in ERRORS:
            print(f"ERROR: {e}", file=sys.stderr)
        return 1
    print("rules_lint: all deep_paths, system_paths, and default list checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
