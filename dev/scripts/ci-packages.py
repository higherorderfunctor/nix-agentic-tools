#!/usr/bin/env python3
"""Partition native package validation, reject incomplete build results and
record main's retention receipts (consumed by cachix-main.py)."""

import argparse
import importlib.util
import json
import os
import re
import subprocess
from pathlib import Path

from artifacts import downloaded

SNAPSHOT_SPEC = importlib.util.spec_from_file_location("snapshot", Path(__file__).parents[2] / "lib/web-docs/snapshot.py")
snapshot = importlib.util.module_from_spec(SNAPSHOT_SPEC)
SNAPSHOT_SPEC.loader.exec_module(snapshot)

# Generated documents are checked by `test`. Patched Hestia has a dedicated
# early cache-writing job; patched Kiro has jobs without cache uploads. The
# CodeQL engines' terms forbid distributing them, and CI builds one of them
# through a check: excluded by prefix, so a new engine can never reach a
# cache-writing shard.
EXCLUDED = {
    "ci-hestia",
    "kiro-cli-rollout-canary",
    "repo-contributing",
    "repo-readme",
}
EXCLUDED_PREFIXES = ("codeql-",)
# Store names never published; test-ci-packages.py holds every cachix-action
# `pushFilter` to this pattern.
PUBLICATION_DENY = re.compile(r"kiro-cli|codeql")
STORE_PATH = re.compile(r"/nix/store/[0-9a-df-np-sv-z]{32}-[A-Za-z0-9+._?=-]+")
# `nix derivation show` wraps this schema version; older Nix prints a bare map.
DERIVATION_SCHEMA = 4


def checked_names(names):
    if not isinstance(names, list) or not names or len(names) != len(set(names)):
        raise ValueError("package enumeration must be a nonempty unique list")
    if any(not re.fullmatch(r"[a-zA-Z0-9_+-]+", name) for name in names):
        raise ValueError("unexpected package attribute name")
    return names


def select_expression(names):
    quoted = " ".join(json.dumps(name) for name in names)
    return f"packages: builtins.listToAttrs (map (name: {{ inherit name; value = packages.${{name}}; }}) [ {quoted} ])"


def partition(names, index, count):
    checked_names(names)
    if not 0 <= index < count:
        raise ValueError("invalid shard index/count")
    universe = sorted(name for name in set(names) - EXCLUDED if not name.startswith(EXCLUDED_PREFIXES))
    selected = universe[index::count]
    if not selected:
        raise ValueError("empty package shard")
    return {"count": count, "index": index, "packages": selected, "universe": universe}


# The update pipeline's input lanes build every other package, the
# deliberately built EXCLUDED members included, but never an engine: its
# runtime proof is the CodeQL smoke check, and an absent engine would be
# fetched from upstream on every input bump.
def update_packages(names):
    packages = sorted(name for name in checked_names(names) if not name.startswith(EXCLUDED_PREFIXES))
    if not packages:
        raise ValueError("empty update package set")
    return packages


def result_rows(results):
    if isinstance(results, dict):
        results = results.get("results")
    if not isinstance(results, list) or not results:
        raise ValueError("missing nix-fast-build results")
    if any(not isinstance(row, dict) for row in results):
        raise ValueError("malformed nix-fast-build result")
    return results


def validate_result_coverage(packages, results):
    if not isinstance(packages, list) or not packages or len(packages) != len(set(packages)):
        raise ValueError("expected package enumeration must be a nonempty unique list")
    results = result_rows(results)
    evaluations = [row for row in results if row.get("type") == "EVAL"]
    if any(not isinstance(row.get("attr"), str) or not isinstance(row.get("success"), bool) or row.get("skipped") for row in evaluations):
        raise ValueError("malformed nix-fast-build evaluation result")
    names = [row["attr"] for row in evaluations]
    if sorted(names) != sorted(packages):
        raise ValueError("evaluated package set differs from the expected package set")

    builds = [row for row in results if row.get("type") == "BUILD"]
    if any(not isinstance(row.get("attr"), str) for row in builds):
        raise ValueError("malformed nix-fast-build build result")
    built = {row["attr"] for row in builds}
    built_drvs = {row["drvPath"] for row in builds if row.get("drvPath")}
    # nix-fast-build may omit drvPath from BUILD rows. Recover it from the
    # corresponding EVAL row so aliases of the same derivation still count.
    built_drvs.update(
        row["drvPath"] for row in evaluations if row["attr"] in built and row.get("drvPath")
    )
    for row in evaluations:
        if row["success"] and row.get("cacheStatus") not in {"cached", "local"} and row["attr"] not in built and row.get("drvPath") not in built_drvs:
            raise ValueError(f"package was neither built nor cached: {row['attr']}")
    return results


def validate_results(plan, results):
    results = validate_result_coverage(plan["packages"], results)
    if any(row.get("success") is not True or row.get("skipped") or row.get("error") for row in results):
        raise ValueError("failed or skipped nix-fast-build result")


def validate_coverage(plans, count):
    if len(plans) != count or sorted(p["index"] for p in plans) != list(range(count)):
        raise ValueError("missing or duplicate shard receipts")
    universe = plans[0]["universe"]
    for plan in plans:
        expected = partition(universe, plan["index"], count)
        if plan != expected:
            raise ValueError("shards disagree on package enumeration or assignment")
    selected = [name for plan in plans for name in plan["packages"]]
    if sorted(selected) != universe:
        raise ValueError("package coverage is incomplete or duplicated")


def store_path(path):
    """Absolute store path for an absolute or basename `path`; refuses anything else."""
    if isinstance(path, str) and not path.startswith("/"):
        path = f"/nix/store/{path}"
    if not isinstance(path, str) or not STORE_PATH.fullmatch(path):
        raise ValueError(f"malformed store path: {path!r}")
    return path


def fixed_outputs(name, outputs):
    """Paths of the outputs that carry a fixed hash, from either derivation schema."""
    paths = []
    for output, spec in outputs.items():
        if not spec.get("hash"):
            continue
        if "path" in spec:
            paths.append(store_path(spec["path"]))
            continue
        if spec.get("method") not in {"flat", "nar"}:
            raise ValueError(f"unsupported fixed-output method in {name}: {spec}")
        full = name if output == "out" else f"{name}-{output}"
        paths.append(snapshot.fixed_path("nix-store", spec["hash"], full, spec["method"] == "nar"))
    return paths


def derivation_graph(shown):
    """`nix derivation show -r` JSON as {drv: (name, input drvs, fixed outputs)}."""
    if "derivations" in shown:
        if shown.get("version") != DERIVATION_SCHEMA:
            raise ValueError(f"unsupported derivation JSON version: {shown.get('version')}")
        shown = shown["derivations"]
    graph = {}
    for key, drv in shown.items():
        inputs = drv["inputs"]["drvs"] if "inputs" in drv else drv["inputDrvs"]
        graph[store_path(key)] = (drv["name"], sorted(map(store_path, inputs)), fixed_outputs(drv["name"], drv["outputs"]))
    return graph


def retention_inventory(roots, derivations, graph):
    """Publishable roots plus every fixed output their build graphs consume.

    `roots` maps output paths to the attributes that selected them and
    `derivations` maps their drvs to one such attribute. Denied derivations
    are never traversed, and a fixed output a denied derivation consumes stays
    denied even when an allowed edge reaches it too. Generic inputs a denied
    derivation reaches only indirectly stay public.
    """
    denied = {drv for drv, (name, _, _) in graph.items() if PUBLICATION_DENY.search(name)}
    payloads = {path for drv in denied for path in graph[drv][2]}
    payloads |= {path for drv in denied for edge in graph[drv][1] for path in graph[edge][2]}
    fixed, seen = {}, set()
    pending = [(drv, attr) for drv, attr in derivations.items()]
    while pending:
        drv, parent = pending.pop()
        if drv in seen or drv in denied:
            continue
        if drv not in graph:
            raise ValueError(f"truncated derivation graph: {drv} (from {parent})")
        seen.add(drv)
        for path in graph[drv][2]:
            fixed.setdefault(path, {"drv": drv, "parent": parent})
        pending.extend((edge, drv) for edge in graph[drv][1])
    public = {path: attrs for path, attrs in roots.items() if not PUBLICATION_DENY.search(" ".join([path, *attrs]))}
    return {"denied": sorted(payloads), "fixed": {path: fixed[path] for path in sorted(set(fixed) - payloads)}, "roots": public}


def planned_roots(plan, results):
    """Every named output and derivation of each verified planned package."""
    validate_results(plan, results)
    roots, derivations = {}, {}
    for row in result_rows(results):
        if row.get("type") != "EVAL":
            continue
        if not isinstance(row.get("outputs"), dict) or not row["outputs"] or not row.get("drvPath"):
            raise ValueError(f"EVAL row lacks outputs or drvPath: {row['attr']}")
        if PUBLICATION_DENY.search(row["attr"]):
            continue
        for path in row["outputs"].values():
            roots.setdefault(store_path(path), []).append(row["attr"])
        derivations[store_path(row["drvPath"])] = row["attr"]
    return roots, derivations


def hestia_roots(package):
    """The published Hestia package and its realized deriver."""
    deriver = subprocess.check_output(["nix-store", "--query", "--deriver", package], text=True).strip()
    if not Path(deriver).is_file():
        raise ValueError(f"Hestia deriver is unknown: {deriver}")
    return {store_path(package): ["ci-hestia"]}, {store_path(deriver): "ci-hestia"}


def retention_receipt(roots, derivations, plan=None):
    """Same-run receipt for this system's protected inventory."""
    shown = json.loads(subprocess.check_output(["nix", "derivation", "show", "--recursive", *derivations]))
    return {
        **retention_inventory(roots, derivations, derivation_graph(shown)),
        "plan": plan, "run": os.environ["GITHUB_RUN_ID"], "sha": os.environ["GITHUB_SHA"], "system": os.environ["SYSTEM"],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    plan = sub.add_parser("plan")
    plan.add_argument("names", type=Path)
    plan.add_argument("index", type=int)
    plan.add_argument("count", type=int)
    plan.add_argument("output", type=Path)
    verify = sub.add_parser("verify")
    verify.add_argument("plan", type=Path)
    verify.add_argument("results", type=Path)
    update_plan = sub.add_parser("update-plan")
    update_plan.add_argument("names", type=Path)
    update_plan.add_argument("output", type=Path)
    update_verify = sub.add_parser("update-verify")
    update_verify.add_argument("packages", type=Path)
    update_verify.add_argument("results", type=Path)
    retention = sub.add_parser("retention")
    retention.add_argument("output", type=Path)
    retention.add_argument("--hestia")
    retention.add_argument("--plan", type=Path)
    retention.add_argument("--results", type=Path)
    coverage = sub.add_parser("coverage")
    coverage.add_argument("directory", type=Path)
    coverage.add_argument("count", type=int)
    args = parser.parse_args()
    if args.command == "plan":
        data = partition(json.loads(args.names.read_text()), args.index, args.count)
        args.output.write_text(json.dumps(data, indent=2) + "\n")
        print(select_expression(data["packages"]))
    elif args.command == "update-plan":
        packages = update_packages(json.loads(args.names.read_text()))
        args.output.write_text(json.dumps(packages) + "\n")
        print(select_expression(packages))
    elif args.command == "verify":
        validate_results(json.loads(args.plan.read_text()), json.loads(args.results.read_text()))
    elif args.command == "retention":
        if args.hestia:
            receipt = retention_receipt(*hestia_roots(args.hestia))
        else:
            plan = json.loads(args.plan.read_text())
            receipt = retention_receipt(*planned_roots(plan, json.loads(args.results.read_text())), plan)
        args.output.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
    elif args.command == "update-verify":
        validate_result_coverage(json.loads(args.packages.read_text()), json.loads(args.results.read_text()))
    else:
        validate_coverage([json.loads(p.read_text()) for p in downloaded(args.directory, "receipt.json")], args.count)


if __name__ == "__main__":
    main()
