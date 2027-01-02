"""Quote BigInt-literal object keys in a copied JavaScript tree, in place.

pi's minifier emits ``{0n:"NONE",1n:"ON_ERROR"}``. V8 reads such a key by its
numeric value, so the property name is ``"0"``, but CodeQL's parser rejects
the literal and drops the whole file, taking every environment read in it out
of the database. This rewrites each key to that numeric string, ``"0":"NONE"``,
which both parsers accept and which names the same property.

Usage: quote-bigint-keys.py <tree>

Only ``*.js`` under a ``node_modules`` directory of <tree> is read; a key
position is a BigInt literal after ``{`` or ``,``, never a value (``x:5n``)
or an equality comparison. One line is printed per rewritten file.
"""

import pathlib
import re
import sys

# `0n:` as a property key: after an opening brace or a comma. The lookahead
# keeps `0n==y` out, and a value position never follows a brace or comma.
BIGINT_KEY = re.compile(r"(?<=[{,])(\s*)(\d+)n(\s*):(?!=)")


def quote_bigint_keys(tree: pathlib.Path) -> int:
    files = 0
    for node_modules in tree.rglob("node_modules"):
        for path in node_modules.rglob("*.js"):
            text = path.read_text(encoding="utf-8", errors="surrogateescape")
            quoted, count = BIGINT_KEY.subn(r'\1"\2"\3:', text)
            if count:
                path.write_text(quoted, encoding="utf-8", errors="surrogateescape")
                print(f"quote-bigint-keys: {count} keys in {path}")
                files += 1
    return files


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: quote-bigint-keys.py <tree>", file=sys.stderr)
        return 2
    tree = pathlib.Path(sys.argv[1])
    if not tree.is_dir():
        print(f"quote-bigint-keys: {tree} is not a directory", file=sys.stderr)
        return 2
    quote_bigint_keys(tree)
    return 0


if __name__ == "__main__":
    sys.exit(main())
