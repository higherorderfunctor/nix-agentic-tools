"""Bind a Reader to one CPA credential, then forward its vendor requests through api-call."""

from collections.abc import Iterable
from dataclasses import dataclass, field
from enum import Enum
import json
from pathlib import Path

from pydantic import AliasPath, Field, HttpUrl, SecretStr, TypeAdapter, ValidationError, field_validator

from credential_usage.transport import (
    DirectHttp,
    FrozenModel,
    HttpPolicy,
    HttpRequest,
    HttpResponse,
    RequestFailure,
    Transport,
    origin,
)


class CpaBinding(FrozenModel):
    """Connect to a registered management endpoint using its runtime key file."""

    endpoint: HttpUrl
    managementKeyFile: str
    pin: str | None = None
    policy: HttpPolicy = HttpPolicy()

    def instance(
        self, deadline: float | None = None, *, bound_standalone_calls: bool = False,
        strip_trailing_lfs: bool = False,
    ) -> "CpaInstance":
        """Load the management key only when running the Reader, with its calls bounded by the deadline."""
        raw_key = Path(self.managementKeyFile).read_bytes().decode()
        key = raw_key.rstrip("\n") if strip_trailing_lfs else raw_key.removesuffix("\n")
        if not key or "\n" in key or "\r" in key:
            raise RequestFailure("invalid management key file")
        http = DirectHttp(self.endpoint, SecretStr(key), self.policy, deadline, bound_standalone_calls)
        return CpaInstance(self.endpoint, http)


class AuthFile(FrozenModel):
    """CPA lists logins alongside disabled accounts and other credential types."""

    account_id: str | None = Field(
        default=None, validation_alias=AliasPath("id_token", "chatgpt_account_id"), repr=False,
    )
    account_type: str | None = None
    auth_index: str | None = None
    disabled: bool = False
    email: str | None = None
    name: str | None = None
    provider: str | None = None

    @field_validator("account_id", mode="before")
    @classmethod
    def optional_header(cls, value: object) -> str | None:
        """Ignore malformed routing metadata without discarding the login."""
        if isinstance(value, str) and value.isascii() and value.isprintable() and value.strip() == value:
            return value or None
        return None

    @field_validator("email", "name", mode="before")
    @classmethod
    def optional_label(cls, value: object) -> str | None:
        """Keep optional attribution independent of credential selection."""
        return value if isinstance(value, str) else None


class AuthFiles(FrozenModel):
    """The credentials response wraps all accounts in a files array."""

    files: tuple[AuthFile, ...]


class ConfiguredKey(FrozenModel):
    """CPA exposes the secret for deduplication and an index for forwarding."""

    api_key: SecretStr | None = Field(default=None, alias="api-key")
    auth_index: str | None = None


class KeyGroup(FrozenModel):
    """A config/api-keys collection groups keys under their upstream base URL."""

    base_url: HttpUrl | None = Field(default=None, alias="base-url")
    keys: tuple[ConfiguredKey, ...] = ()

    @field_validator("base_url", mode="before")
    @classmethod
    def empty_base_is_absent(cls, value: object) -> object:
        """Skip groups with no base URL without accepting malformed URLs."""
        return None if value == "" else value


key_groups = TypeAdapter(tuple[KeyGroup, ...])


class UnknownBinding(Enum):
    """A Reader with no unique eligible credential cannot attribute a capture."""

    ABSENT = "no matching credential"
    AMBIGUOUS = "ambiguous credentials"


@dataclass(frozen=True)
class CpaInstance:
    """Use this instance's management transport to discover and pin a vendor credential."""

    url: HttpUrl
    management: Transport

    def call(self, path: str, payload: str | None = None) -> HttpResponse:
        """Send the management endpoint its JSON payload through the instance binding."""
        try:
            return self.management.request(
                HttpRequest(
                    method="GET" if payload is None else "POST",
                    url=HttpUrl(f"{str(self.url).rstrip('/')}/{path}"),
                    headers={"Content-Type": "application/json"},
                    body=payload,
                )
            )
        except RequestFailure as error:
            if error.status is not None and not 200 <= error.status < 300 and error.source is None:
                error.source = "management"
            raise

    def bind(
        self,
        discovery_base: HttpUrl,
        *,
        provider: str | None = None,
        surfaces: tuple[str, ...] | None = None,
        pin: str | None = None,
    ) -> "CpaTransport | UnknownBinding":
        """Use a registered pin directly, or verify a selection against the specified discovery source."""
        if provider is not None and surfaces is not None:
            raise RequestFailure("conflicting CPA discovery sources")
        if provider is None and surfaces is None:
            return CpaTransport(self, discovery_base, pin) if pin else UnknownBinding.ABSENT
        candidates: list[tuple[str | SecretStr, CpaTransport]] = []
        try:
            if provider is not None:
                accounts = AuthFiles.model_validate_json(
                    self.call("v8/management/credentials").body
                )
                candidates.extend(
                    (login.auth_index, CpaTransport(
                        self, discovery_base, login.auth_index, login.email or login.name, login.account_id,
                    ))
                    for login in accounts.files
                    if login.provider == provider
                    and login.account_type == "oauth"
                    and not login.disabled
                    and login.auth_index
                )
            elif surfaces is not None:
                for key in self.endpoint_keys(discovery_base, surfaces):
                    if key.auth_index and key.api_key:
                        candidates.append((key.api_key, CpaTransport(self, discovery_base, key.auth_index)))
        except ValidationError:
            raise RequestFailure("invalid CPA discovery response") from None
        distinct: dict[str | SecretStr, CpaTransport] = {}
        for identity, candidate in candidates:
            if pin is None or candidate.auth_index == pin:
                distinct.setdefault(identity, candidate)
        if not distinct:
            return UnknownBinding.ABSENT
        if len(distinct) > 1:
            return UnknownBinding.AMBIGUOUS
        return next(iter(distinct.values()))

    def key_collection(self, surface: str) -> HttpResponse | None:
        """Fetch a provider collection, returning None only when management reports it absent."""
        try:
            return self.call(f"v8/management/config/api-keys/{surface}")
        except RequestFailure as error:
            if error.source == "management" and error.status == 404:
                return None
            raise

    def endpoint_keys(
        self, discovery_base: HttpUrl, surfaces: tuple[str, ...]
    ) -> Iterable[ConfiguredKey]:
        """Yield keys at the discovery base path or below it on the same origin."""
        prefix = (discovery_base.path or "").rstrip("/") + "/"
        for surface in surfaces:
            response = self.key_collection(surface)
            if response is None:
                continue
            for group in key_groups.validate_json(response.body, strict=True):
                base = group.base_url
                if (
                    base
                    and origin(base) == origin(discovery_base)
                    and ((base.path or "").rstrip("/") + "/").startswith(prefix)
                ):
                    yield from group.keys


@dataclass(frozen=True)
class CpaTransport:
    """Send only the selected index and token placeholder to CPA for the bound vendor."""

    instance: CpaInstance
    discovery_base: HttpUrl
    auth_index: str
    account_name: str | None = None
    account_id: str | None = field(default=None, repr=False)

    def request(self, request: HttpRequest) -> HttpResponse:
        """Forward quota requests anywhere on the discovery origin and check both HTTP statuses."""
        payload = {
            "method": request.method,
            "url": str(request.url),
            "auth_index": self.auth_index,
            "header": request.bearer_headers(self.discovery_base, "$TOKEN$"),
        }
        if request.body is not None:
            payload["data"] = request.body
        outer = self.instance.call("v8/management/requests/api-call", json.dumps(payload))
        try:
            return HttpResponse.model_validate_json(outer.body).checked(source="vendor")
        except ValidationError:
            raise RequestFailure("invalid CPA api-call response") from None
