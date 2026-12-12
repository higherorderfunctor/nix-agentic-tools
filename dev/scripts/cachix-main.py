#!/usr/bin/env python3
"""Pin main's public package inventory in Cachix, one manifest per native system.

Subcommands run in order in ci.yml's `cachix-main-pins` job: `assemble` checks
same-run receipts, `preflight` walks narinfo closures and audits them,
`realise` substitutes every path, `manifest` registers the reference manifest,
and `publish` pins it. Nothing is pushed or pinned unless
CACHIX_MAIN_PINS_WRITE is exactly `true`.
"""

import argparse
import concurrent.futures
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

from artifacts import downloaded

SPEC = importlib.util.spec_from_file_location("ci_packages", Path(__file__).with_name("ci-packages.py"))
ci = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ci)

CACHE = "nix-agentic-tools"
KEEP = {"tag": "Revisions", "contents": 1}


def fail(errors):
    """Annotate every error and stop; one missing path fails the job."""
    for error in errors:
        print(f"::error::{error}")
    if errors:
        sys.exit(1)


def expected_snapshots():
    """{name: fixed path} for every mkSnapshot recipe site at this checkout."""
    sites = subprocess.check_output(["git", "grep", "-l", r"\.mkSnapshot {", "--", "*.nix"], text=True).split()
    expected = {}
    for site in sites:
        text = Path(site).read_text()
        names = re.findall(r'\.mkSnapshot \{\n\s+name = "([^"\n]+)";$', text, re.MULTILINE)
        if len(names) != 1:
            raise ValueError(f"unrecognized mkSnapshot site: {site}")
        fields = ci.snapshot.pin_fields(text)
        expected[names[0]] = ci.snapshot.fixed_path("nix-store", fields["hash"], f"{names[0]}-{fields['snapshotDate']}")
    return expected


def assemble(receipts, systems, count, run, sha, snapshots):
    """Per-system inventory from receipts that prove one complete run, or the errors."""
    errors, inventory = [], {}
    for receipt in receipts:
        if (receipt["run"], receipt["sha"], receipt["system"] in systems) != (run, sha, True):
            errors.append(f"stale or foreign receipt: run {receipt['run']} sha {receipt['sha']} system {receipt['system']}")
    hestia = [r for r in receipts if r["plan"] is None]
    if [(r["system"], list(r["roots"].values())) for r in hestia] != [("x86_64-linux", [["ci-hestia"]])]:
        errors.append(f"expected exactly one Linux Hestia receipt at {sha}")
    for system in systems:
        mine = [r for r in receipts if r["system"] == system]
        shards = [r for r in mine if r["plan"] is not None]
        try:
            ci.validate_coverage([r["plan"] for r in shards], count)
        except ValueError as error:
            errors.append(f"{system} at {sha}: {error}")
        for shard in shards:
            public = {name for name in shard["plan"]["packages"] if not ci.PUBLICATION_DENY.search(name)}
            attrs = {attr for selected in shard["roots"].values() for attr in selected}
            if attrs != public:
                errors.append(f"{system} shard {shard['plan']['index']} at {sha}: roots differ from plan: {sorted(public ^ attrs)}")
        roots = {ci.store_path(p): a for r in mine for p, a in r["roots"].items()}
        fixed = {ci.store_path(p): v for r in mine for p, v in r["fixed"].items()}
        denied = {ci.store_path(p) for r in mine for p in r["denied"]}
        errors += [f"{system} at {sha}: snapshot {name} {path} is not a fixed input" for name, path in snapshots.items() if path not in fixed]
        errors += [f"{system} at {sha}: denied payload selected: {path}" for path in sorted(denied & (roots.keys() | fixed.keys()))]
        inventory[system] = {"denied": sorted(denied), "fixed": fixed, "roots": roots}
    return inventory, errors


def nix_config():
    """flake.nix `nixConfig`, the one source of this repository's substituters and keys."""
    return json.loads(subprocess.check_output(["nix-instantiate", "--eval", "--strict", "--json", "--expr", "(import ./flake.nix).nixConfig"]))


def substituters():
    """Project cache first, then flake.nix's other substituters, then cache.nixos.org."""
    project = f"https://{CACHE}.cachix.org"
    return [project, *(url for url in nix_config()["extra-substituters"] if url != project), "https://cache.nixos.org"]


def lookup(path, caches):
    """Narinfo facts from the first cache holding `path`, None when all answer 404."""
    for cache in caches:
        for attempt in range(3):
            try:
                with urllib.request.urlopen(f"{cache}/{Path(path).name.split('-', 1)[0]}.narinfo", timeout=30) as response:
                    fields = dict(line.split(": ", 1) for line in response.read().decode().splitlines() if ": " in line)
                return {"fileSize": int(fields["FileSize"]) if "FileSize" in fields else None, "narSize": int(fields["NarSize"]),
                        "provider": cache, "references": [ci.store_path(r) for r in fields.get("References", "").split()]}
            except urllib.error.HTTPError as error:
                if error.code == 404:
                    break
                if attempt == 2:
                    raise
            except OSError:
                if attempt == 2:
                    raise
            time.sleep(2 ** attempt)
    return None


def closure(paths, caches):
    """Memoized recursive narinfo walk: ({path: facts}, missing, transport errors)."""
    facts, missing, failed, pending = {}, [], {}, set(paths)
    with concurrent.futures.ThreadPoolExecutor(16) as pool:
        while pending:
            batch = sorted(pending)
            futures = {path: pool.submit(lookup, path, caches) for path in batch}
            pending = set()
            for path, future in futures.items():
                try:
                    found = future.result()
                except OSError as error:
                    failed[path] = str(error)
                    continue
                if found is None:
                    missing.append(path)
                    continue
                facts[path] = found
                pending.update(found["references"])
            pending -= facts.keys() | set(missing) | failed.keys()
    return facts, missing, failed


def preflight(inventory, caches, free):
    """Size, provider and audit report over every system's closure, and its errors."""
    report, errors, union = {}, [], {}
    for system, held in inventory.items():
        facts, missing, failed = closure(held["roots"].keys() | held["fixed"].keys(), caches)
        union.update(facts)
        errors += [f"{system}: missing from every substituter: {path}" for path in missing]
        errors += [f"{system}: narinfo lookup failed for {path}: {error}" for path, error in failed.items()]
        errors += [f"{system}: forbidden path in public closure: {path}" for path in facts
                   if ci.PUBLICATION_DENY.search(path) or path in held["denied"]]
        selected = {p: {"class": "root", "from": a} for p, a in held["roots"].items()}
        selected |= {p: {"class": "fixed", "from": v} for p, v in held["fixed"].items()}
        for path, row in selected.items():
            row["provider"] = facts.get(path, {}).get("provider", "unknown")
        report[system] = summary(facts) | {"fixed": len(held["fixed"]), "missing": missing, "roots": len(held["roots"]), "selected": selected}
    report["union"] = summary(union)
    if report["union"]["narSize"] > free:
        errors.append(f"materializing needs {report['union']['narSize']} bytes unpacked; /nix has {free} free")
    return report, errors


def summary(facts):
    """Counts and sizes, split by whether the project cache retains each path."""
    retained = [f for f in facts.values() if f["provider"].startswith(f"https://{CACHE}.")]
    sizes = [f["fileSize"] for f in retained]
    return {"external": len(facts) - len(retained), "narSize": sum(f["narSize"] for f in facts.values()), "paths": len(facts),
            "retained": len(retained), "retainedFileSize": "unknown" if None in sizes else sum(sizes)}


def manifest(system, paths, work):
    """Register a text store object whose direct references are exactly `paths`."""
    listing = work / f"{system}.json"
    listing.write_text(json.dumps(sorted(paths)))
    expression = (f"builtins.toFile \"{CACHE}-main-{system}\" (builtins.concatStringsSep \"\\n\""
                  f" (map builtins.storePath (builtins.fromJSON (builtins.readFile {listing}))))")
    path = json.loads(subprocess.check_output(["nix-instantiate", "--eval", "--strict", "--read-write-mode", "--json", "--expr", expression]))
    references = subprocess.check_output(["nix-store", "--query", "--references", path], text=True).split()
    if sorted(references) != sorted(paths):
        fail([f"{system}: manifest {path} references differ from the inventory by {sorted(set(references) ^ set(paths))}"])
    return path


def pin_state(name):
    """Latest revision of pin `name`, or None when it does not exist."""
    result = subprocess.run(["cachix", "pins", "get", CACHE, name, "--json"], capture_output=True, text=True)
    return json.loads(result.stdout) if result.returncode == 0 else None


def publish(manifests, snapshots, sha):
    """Advance each main pin while main still points at `sha`, then demote staged docs pins."""
    advanced = []
    try:
        advance(manifests, sha, advanced)
    except subprocess.CalledProcessError as error:
        fail([f"{error.cmd[:3]} failed at {sha}; advanced: {advanced or 'none'}; rerun retries idempotently"])
    for path in snapshots.values():
        name = "pending-docs-" + Path(path).name.split("-", 1)[0]
        state = pin_state(name)
        if state and state["lastRevision"]["storePath"] == path and state["keep"] == KEEP:
            subprocess.run(["cachix", "pin", CACHE, name, path, "--keep-days", "1"], check=True)
    print(f"pinned {', '.join(advanced)} at {sha}")


def advance(manifests, sha, advanced):
    """Push and pin each manifest, appending each pin name to `advanced` once it reads back."""
    for system, path in manifests.items():
        head = subprocess.check_output(["git", "ls-remote", "origin", "refs/heads/main"], text=True).split()[0]
        if head != sha:
            fail([f"main moved to {head}; not pinning {sha} (advanced: {advanced or 'none'})"])
        name, state = f"main-{system}", pin_state(f"main-{system}")
        if not state or state["lastRevision"]["storePath"] != path or state["keep"] != KEEP:
            subprocess.run(["cachix", "push", CACHE, path], check=True)
            subprocess.run(["cachix", "pin", CACHE, name, path, "--keep-revisions", "1"], check=True)
            state = pin_state(name)
        if not state or (state["lastRevision"]["storePath"], state["keep"]) != (path, KEEP):
            fail([f"{name} did not read back {path} (advanced: {advanced or 'none'})"])
        advanced.append(name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["assemble", "preflight", "realise", "manifest", "publish"])
    parser.add_argument("work", type=Path, help="directory holding downloaded receipts and this job's outputs")
    args = parser.parse_args()
    work, sha = args.work, os.environ["GITHUB_SHA"]
    if args.command == "assemble":
        receipts = [json.loads(p.read_text()) for p in downloaded(work / "receipts", "retention.json")]
        inventory, errors = assemble(receipts, os.environ["EXPECTED_SYSTEMS"].split(), int(os.environ["SHARD_COUNT"]),
                                     os.environ["GITHUB_RUN_ID"], sha, expected_snapshots())
        (work / "inventory.json").write_text(json.dumps(inventory, indent=2, sort_keys=True))
        fail(errors)
    inventory = json.loads((work / "inventory.json").read_text())
    pinned = {system: sorted(held["roots"].keys() | held["fixed"].keys()) for system, held in inventory.items()}
    if args.command == "preflight":
        report, errors = preflight(inventory, substituters(), shutil.disk_usage("/nix").free)
        (work / "report.json").write_text(json.dumps(report, indent=2, sort_keys=True))
        print(json.dumps({k: {n: v for n, v in row.items() if n != "selected"} for k, row in report.items()}, indent=2, sort_keys=True))
        fail(errors)
    elif args.command == "realise":
        options = ["--option", "builders", "", "--option", "max-jobs", "0", "--option", "fallback", "false",
                   "--option", "extra-substituters", " ".join(substituters()),
                   "--option", "extra-trusted-public-keys", " ".join(nix_config()["extra-trusted-public-keys"])]
        union = sorted({path for paths in pinned.values() for path in paths})
        for start in range(0, len(union), 500):
            subprocess.run(["nix-store", "--realise", *options, *union[start:start + 500]], check=True, stdout=subprocess.DEVNULL)
    elif args.command == "manifest":
        manifests = {system: manifest(system, paths, work) for system, paths in pinned.items()}
        (work / "manifests.json").write_text(json.dumps(manifests, indent=2, sort_keys=True))
        for system, path in manifests.items():
            print(f"would pin main-{system} -> {path} ({len(pinned[system])} direct references) at {sha}")
    elif os.environ.get("CACHIX_MAIN_PINS_WRITE") == "true":
        publish(json.loads((work / "manifests.json").read_text()), expected_snapshots(), sha)
    else:
        print("preview: CACHIX_MAIN_PINS_WRITE is not `true`; nothing pushed or pinned")


if __name__ == "__main__":
    main()
