"""The routing helper runs this CLI with a key file and billing reset to get one spend observation."""

import argparse
from collections.abc import Callable, Mapping, Sequence
from datetime import UTC, datetime
from math import isfinite
import os
from pathlib import Path
import sys

from credential_usage.envelope import Name
from credential_usage.transport import DirectHttp, RequestFailure, reader_deadline
from pydantic import HttpUrl, SecretStr, TypeAdapter, ValidationError

from .reader import COSTS_ENDPOINT, read_costs


def admin_key(path: Path) -> SecretStr:
    """Read one printable bearer token; report file and encoding failures without their inputs."""
    try:
        token = path.read_text(encoding="ascii").rstrip("\r\n")
    except (OSError, ValueError):
        raise RequestFailure("admin key file unavailable") from None
    if not token or not token.isprintable() or " " in token:
        raise RequestFailure("invalid admin key file")
    return SecretStr(token)


def main(argv: Sequence[str], env: Mapping[str, str], clock: Callable[[], datetime], endpoint: HttpUrl = COSTS_ENDPOINT) -> int:
    """Print the complete observation on success, or a public reason on stderr on failure."""
    parser = argparse.ArgumentParser(prog="openai-platform-usage")
    parser.add_argument("--admin-key-file", required=True, type=Path)
    parser.add_argument("--limit", type=float, metavar="USD", help="monthly USD allowance; requires --reset-day")
    parser.add_argument("--organization", required=True, help="organization ID matching the admin key and grant")
    parser.add_argument("--pool", required=True)
    parser.add_argument("--reset-day", type=int, choices=range(1, 29))
    args = parser.parse_args(argv)
    if args.limit is not None:
        if not isfinite(args.limit) or args.limit <= 0:
            parser.error("--limit must be a finite positive USD amount")
        if args.reset_day is None:
            parser.error("--limit requires --reset-day")
        if args.reset_day != 1:
            parser.error("--limit requires a calendar month (--reset-day 1)")
    try:
        TypeAdapter(Name).validate_python(args.pool)
        if not args.organization.isascii() or not args.organization.startswith("org-") or not args.organization[4:].isalnum():
            parser.error("argument --organization: expected an organization ID")
    except ValidationError:
        parser.error("argument --pool: expected a nonblank name")
    try:
        deadline = reader_deadline(env)
        http = DirectHttp(endpoint, admin_key(args.admin_key_file), deadline=deadline, bound_standalone_calls=True)
        result = read_costs(http, endpoint, clock(), args.reset_day or 1, args.pool, args.organization, args.limit)
    except RequestFailure as error:
        print(f"usage: {error}", file=sys.stderr)
        return 1
    except ValidationError:
        print("usage: invalid spend observation", file=sys.stderr)
        return 1
    print(result.model_dump_json())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.environ, lambda: datetime.now(UTC)))
