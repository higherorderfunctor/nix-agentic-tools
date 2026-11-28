"""Resolve the Manager+ index used to attribute OpenAI Platform project spend."""

from cliproxyapi.usage.transport import CpaInstance, UnknownBinding
from credential_usage.transport import RequestFailure
from pydantic import HttpUrl


OPENAI_BASE = HttpUrl("https://api.openai.com/v1")


def project_index(instance: CpaInstance, pin: str | None) -> str:
    """Return the project's pinned index for accounting without sending a vendor request."""
    selected = instance.bind(OPENAI_BASE, pin=pin.strip() if pin else None)
    if isinstance(selected, UnknownBinding):
        raise RequestFailure("OpenAI Platform requires a pinned project index")
    return selected.auth_index
