"""Validate the Reader identity and exact window bindings used by collection and replay."""

from typing import Annotated, Literal, Self

from credential_usage.envelope import WindowId
from credential_usage.transport import FrozenModel
from pydantic import BaseModel, Field, StrictStr, StringConstraints, model_validator

Nonempty = Annotated[StrictStr, StringConstraints(min_length=1)]


class Registration(FrozenModel):
    """Bind a Reader response to its registered pool label and optional credential pin."""

    pin: Nonempty | None
    readerPool: Nonempty


class MeterSpec(FrozenModel, extra="forbid"):
    """Bind one exact Reader window to its layer and the offered models it covers."""

    baseline: bool
    layer: Nonempty
    models: Annotated[tuple[Nonempty, ...], Field(min_length=1)]
    window: WindowId


class LayerRegistration(Registration):
    """Keep configured layers visible even if no meter on a Reader supplies them."""

    layers: tuple[Nonempty, ...]
    meters: dict[Nonempty, MeterSpec]

    @model_validator(mode="after")
    def unique_window_bindings(self) -> Self:
        """Refuse competing registrations for one Reader window or a missing layer."""
        if len({meter.window for meter in self.meters.values()}) != len(self.meters):
            raise ValueError("duplicate-window-registration")
        for meter in self.meters.values():
            if meter.layer not in self.layers:
                raise ValueError("unknown-meter-layer")
        return self


Amount = Annotated[float, Field(strict=True, ge=0, allow_inf_nan=False)]
Positive = Annotated[Amount, Field(gt=0)]


class LimitValues(BaseModel):
    """Carry the capacity, routes, and role shared by input and output limits."""

    capacity: Positive
    models: Annotated[list[Nonempty], Field(min_length=1)]
    role: Literal["gate", "pace"]


class LimitSpec(LimitValues, extra="forbid"):
    """Bind a Reader window to one configured limit."""

    window: Nonempty


class Route(BaseModel):
    """Carry one configured model identity into ranking."""

    id: Nonempty
    maker: StrictStr | None
    model: Nonempty
