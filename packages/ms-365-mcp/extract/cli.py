"""Extract the option table ms-365-mcp-server prints with `--help`.

Reads the help text on stdin and writes `{"cli": {"options": {<flag>: <record>}}}`
to stdout: one record per row of the `Options:` list commander prints, with
`short`, `value` (`none`, `required` or `optional`), `negated` and `description`.
A row is keyed by its long flag, or by its short flag when it has none, and a
description wrapped over several lines is joined back into one.

The server is asked for its own table because the commander program that holds
it is a module-private const upstream, which cannot be imported. Callers pipe the
server's help into this script: the recipe's `passthru.extracted`, whose output
CI carries into the owner's committed sidecar, and `checks/extraction.nix`, which
feeds it saved help text. A line inside the list that is neither a row nor the
wrapped rest of one stops the extraction, so a format change fails the build
instead of yielding a table that reads right.
"""

import json
import re
import sys

# One row as commander prints it: the two columns of the list indent, the flags
# (`-v`, `--login`, `-V, --version`), a required `<name>` or an optional `[name]`
# value, then two or more spaces and the description.
OPTION = re.compile(
    r"^ {2}(?:(?P<short>-[A-Za-z])(?:, )?)?(?P<long>--[A-Za-z0-9][A-Za-z0-9-]*)?"
    r"(?: (?P<value><[^<>\s]+>|\[[^\[\]\s]+\]))?(?: {2,}(?P<description>\S.*))?$"
)
# The option list ends at the next section header or at the end of the help.
OPTIONS = re.compile(r"^Options:\n(.*?)(?=^[A-Z][A-Za-z ]+:\n|\Z)", re.MULTILINE | re.DOTALL)
# A wrapped description line starts past the list indent: commander pads every
# row to the longest flag of the table before it wraps the description.
CONTINUATION = "   "


def parse_options(text):
    """Return `{<flag>: <record>}` for the option list in the help `text`."""
    section = OPTIONS.search(text)
    if not section:
        raise SystemExit("ms-365-help: no Options section in the help output")
    options = {}
    previous = None
    for line in section.group(1).splitlines():
        if not line.strip():
            continue
        if line.startswith(CONTINUATION) and previous is not None:
            previous["description"] += " " + line.strip()
            continue
        match = OPTION.match(line)
        if not match or not (match["short"] or match["long"]):
            raise SystemExit(f"ms-365-help: option line not understood: {line!r}")
        short, long, value = match["short"], match["long"], match["value"]
        flag = long or short
        if flag in options:
            raise SystemExit(f"ms-365-help: an option is listed twice: {flag}")
        previous = options[flag] = {
            "description": match["description"] or "",
            # Commander negates every long flag that starts with `--no-`.
            "negated": long is not None and long.startswith("--no-"),
            "short": short,
            "value": "none" if value is None else {"<": "required", "[": "optional"}[value[0]],
        }
    if not options:
        raise SystemExit("ms-365-help: the option table is empty")
    return options


if __name__ == "__main__":
    options = parse_options(sys.stdin.read())
    json.dump({"cli": {"options": options}}, sys.stdout, indent=2, sort_keys=True)
    sys.stdout.write("\n")
