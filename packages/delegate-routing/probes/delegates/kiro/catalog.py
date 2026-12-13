#!/usr/bin/env python3
"""Emit canonical model tool specs from wire2.sh for mx-replay.sh, optionally checking inventory."""

import json
import re
import sys
from pathlib import Path
from typing import Any

DIRECT = set("execute_bash fs_write invoke_sub_agent load_resource read_file str_replace tool_call".split())
DEFERRED = {"update_session_information"}
HEADLESS_DEFERRED = {"code", "createHook", "job_cancel", "job_list", "knowledge"}


def read_catalog(wire: Path) -> dict[str, dict[str, Any]]:
    """Read the one model request in a catalog replay; refuse missing or malformed specs."""
    frames = (json.loads(line) for line in wire.read_text().splitlines())
    requests = [json.loads(frame["body"]) for frame in frames
                if "GenerateAssistantResponse" in frame["target"] and "body" in frame]
    if len(requests) != 1:
        raise ValueError(f"expected one model request, got {len(requests)}")
    message = requests[0]["conversationState"]["currentMessage"]["userInputMessage"]
    tools = message["userInputMessageContext"]["tools"]
    if not isinstance(tools, list) or not tools:
        raise ValueError("expected a nonempty tool catalog")
    catalog = {}
    for entry in tools:
        spec = entry["toolSpecification"]
        name, description, schema = spec["name"], spec["description"], spec["inputSchema"]["json"]
        if (not isinstance(name, str) or not name or name in catalog
                or not isinstance(description, str) or not description
                or not isinstance(schema, dict)):
            raise ValueError(f"invalid or duplicate tool spec: {name!r}")
        catalog[name] = entry
    return catalog


def deferred_tools(description: str) -> set[str]:
    """Return the tool:: IDs in load_resource's Tools section; refuse a missing section or an unparsed list item.

    Every bulleted or numbered Markdown list item must parse, whatever its padding or trailing text, so no visible entry is skipped.
    """
    sections = re.split(r"^## Resource Type: ", description, flags=re.MULTILINE)
    tools = [section for section in sections if section.startswith("Tools\n")]
    if len(tools) != 1:
        raise ValueError(f"expected one load_resource Tools section, got {len(tools)}")
    deferred = set()
    for line in tools[0].splitlines():
        if re.match(r"\s*(?:[-*+]|\d+[.)])\s", line):
            entry = re.match(r'\s*(?:[-*+]|\d+[.)])\s+id\s*:\s*"tool::([^"]+)"', line)
            if not entry:
                raise ValueError(f"unparsed Tools entry: {line!r}")
            deferred.add(entry[1])
    return deferred


def check_inventory(catalog: dict[str, dict[str, Any]], mode: str) -> None:
    """Pin direct and deferred tools for both workflows-off launchers, not prose hints."""
    deferred = deferred_tools(catalog["load_resource"]["toolSpecification"]["description"])
    expected = DEFERRED | (HEADLESS_DEFERRED if mode == "headless" else set())
    for label, actual, wanted in (("direct", set(catalog), DIRECT), ("deferred", deferred, expected)):
        if actual != wanted:
            raise ValueError(f"{label} tools: missing={sorted(wanted - actual)} unexpected={sorted(actual - wanted)}")
    invoke = catalog["invoke_sub_agent"]["toolSpecification"]["description"]
    if not re.search(r"^Available sub-agents:\n(?:- .*\n)*- introspect:", invoke, re.MULTILINE):
        raise ValueError("invoke_sub_agent no longer describes the introspect agent")


if __name__ == "__main__":
    wire, *inventory_mode = sys.argv[1:]
    try:
        catalog = read_catalog(Path(wire))
        if inventory_mode:
            check_inventory(catalog, *inventory_mode)
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"catalog: {error}")
    print(json.dumps(catalog, sort_keys=True, indent=2))
