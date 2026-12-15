#!/usr/bin/env python3
"""Pin what main publishes in Cachix, one manifest store object per system.

ci.yml's `cachix-main-pins` job runs `manifest` once the package shards and
publish-hestia have pushed: per system it evaluates the packages they built
(plus Linux Hestia), adds every fixed-output input of their build graphs,
substitutes both sets and registers a text object whose references are exactly
that inventory. `publish` pins each manifest as main-<system>, and only when
CACHIX_MAIN_PINS_WRITE is exactly `true`.
"""

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

SPEC = importlib.util.spec_from_file_location("ci_packages", Path(__file__).with_name("ci-packages.py"))
ci = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ci)

CACHE = "nix-agentic-tools"
# The `pushFilter` of every credentialed cachix-action step in the workflows:
# a path it matches was never published, so there is nothing to pin.
# test-ci-packages.py holds the workflows to this pattern.
UNPUBLISHED = re.compile(r"kiro-cli|codeql")


def fail(message):
    """Annotate `message` and end the job."""
    print(f"::error::{message}")
    sys.exit(1)


def json_output(command):
    """Parsed stdout of `command`, which must print JSON."""
    return json.loads(subprocess.check_output(command, text=True))


def derivations(installables, recursive=False):
    """{drv: derivation} from `nix derivation show` of `installables`, or of their closure when `recursive`."""
    command = ["nix", "derivation", "show", "--json", *(["--recursive"] if recursive else []), *installables]
    shown = json_output(command)
    if shown["version"] != 4:
        fail(f"unsupported derivation JSON version {shown['version']}")
    return shown["derivations"]


def outputs(drvs):
    """Paths of the outputs of the store derivation paths `drvs`, whether built or not."""
    return subprocess.check_output(["nix-store", "--query", "--outputs", *drvs], text=True).split()


def fixed_outputs(derivations):
    """Paths of the outputs that carry a content hash in recursive `nix derivation show` JSON."""
    return outputs([f"/nix/store/{drv}" for drv, derivation in derivations.items()
                    if any("hash" in output for output in derivation["outputs"].values())])


def inventory(system):
    """Paths to pin for `system`: what its package shards build plus Linux Hestia, and every fixed input of their graphs, minus unpublished paths."""
    names = json_output(["nix", "eval", "--json", f".#.ciPackages.{system}", "--apply", "builtins.attrNames"])
    planned = sorted(ci.partition(names, 0, 1)["universe"] + (["ci-hestia"] if system == "x86_64-linux" else []))
    built = [f"/nix/store/{drv}" for drv in derivations([f".#.ciPackages.{system}.{attr}" for attr in planned])]
    return sorted(path for path in outputs(built) + fixed_outputs(derivations(built, recursive=True)) if not UNPUBLISHED.search(path))


def nix_config():
    """flake.nix `nixConfig`, the one source of this repository's substituters and keys."""
    return json_output(["nix-instantiate", "--eval", "--strict", "--json", "--expr", "(import ./flake.nix).nixConfig"])


def manifest(system, paths, work):
    """Store path of a text object whose references are exactly the valid store `paths`; fails otherwise."""
    listing = work / f"{system}.json"
    listing.write_text(json.dumps(paths))
    expression = (f'builtins.toFile "{CACHE}-main-{system}" (builtins.concatStringsSep "\\n"'
                  f" (map builtins.storePath (builtins.fromJSON (builtins.readFile {listing}))))")
    path = json_output(["nix-instantiate", "--eval", "--read-write-mode", "--json", "--expr", expression])
    references = subprocess.check_output(["nix-store", "--query", "--references", path], text=True).split()
    if sorted(references) != paths:
        fail(f"main-{system}: manifest {path} references differ from the inventory by {sorted(set(references) ^ set(paths))}")
    return path


def publish(manifests, sha):
    """Push and pin each manifest as main-<system> while origin/main still equals `sha`."""
    for pin, path in manifests.items():
        head = subprocess.check_output(["git", "ls-remote", "origin", "refs/heads/main"], text=True).split()[0]
        if head != sha:
            fail(f"main is {head}, not {sha}: {pin} left unchanged")
        subprocess.run(["cachix", "push", CACHE, path], check=True)
        subprocess.run(["cachix", "pin", CACHE, pin, path, "--keep-revisions", "1"], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["manifest", "publish"])
    parser.add_argument("work", type=Path, help="directory holding this job's manifests.json")
    args = parser.parse_args()
    manifests = args.work / "manifests.json"
    if args.command == "manifest":
        args.work.mkdir(exist_ok=True)
        config = nix_config()
        options = ["--option", "builders", "", "--option", "max-jobs", "0", "--option", "fallback", "false",
                   "--option", "extra-substituters", " ".join(config["extra-substituters"]),
                   "--option", "extra-trusted-public-keys", " ".join(config["extra-trusted-public-keys"])]
        built = {}
        for system in sorted(json_output(["nix", "eval", "--json", ".#ciPackages", "--apply", "builtins.attrNames"])):
            paths = inventory(system)
            subprocess.run(["nix-store", "--realise", *options, *paths], check=True, stdout=subprocess.DEVNULL)
            built[f"main-{system}"] = manifest(system, paths, args.work)
            print(f"main-{system}: {len(paths)} direct references", flush=True)
        manifests.write_text(json.dumps(built, indent=2, sort_keys=True))
    elif os.environ.get("CACHIX_MAIN_PINS_WRITE") == "true":
        publish(json.loads(manifests.read_text()), os.environ["GITHUB_SHA"])
    else:
        print("preview: CACHIX_MAIN_PINS_WRITE is not `true`; nothing pushed or pinned")


if __name__ == "__main__":
    main()
