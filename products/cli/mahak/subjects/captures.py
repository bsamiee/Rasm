"""Pictures of one thing with their origin, the conditions of each view and the settled assessment they can carry."""

from collections.abc import Mapping
from enum import auto, StrEnum
from pathlib import Path
from typing import Annotated

import msgspec
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Channel, Form, View

from rasm.records.fields import Finite, Name, NonNegative, Positive

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ORIGINS]


class Route(StrEnum):
    """How a thing reached its pictures, each way open to different losses."""

    PICTURE = auto()
    PHOTOGRAPH = auto()
    SCAN = auto()
    MAPS = auto()
    CPU = auto()
    GPU = auto()
    HOST = auto()
    EXCHANGE = auto()

    @property
    def recorded(self) -> bool:
        """Whether an instrument recorded a real thing, which has no revision and no renderer."""
        return self in {Route.PHOTOGRAPH, Route.SCAN}


class Scale(StrEnum):
    """How the physical width of a source is known."""

    STATED = auto()
    ESTIMATED = auto()
    ASSUMED = auto()


class Provenance(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The origin of a source, with what identifies its producer, its specimen and its renderer."""

    route: Route
    producer: str = ""
    revision: str = ""
    specimen: str = ""
    input: str = ""
    renderer: str = ""
    output_transform: str = ""
    scale: Scale = Scale.STATED
    settings: Mapping[str, str] = {}

    @property
    def production(self) -> tuple[Route, str]:
        """Route and producer every candidate of one round shares, a recording standing for any instrument."""
        return self.route, "" if self.route.recorded else self.producer

    @property
    def lacking(self) -> tuple[str, ...]:
        """What the ledger still needs to identify the source and its renderer."""
        stated = {
            "route": "" if self.route is Route.PICTURE else self.route,
            "producer": self.producer,
            "specimen": self.specimen,
            "input": self.input,
            "output transform": self.output_transform,
            **({} if self.route.recorded else {"revision": self.revision, "renderer": self.renderer}),
        }
        return tuple(name for name, text in stated.items() if not text.strip())

    @property
    def identified(self) -> bool:
        """Whether the ledger can identify the source and its renderer."""
        return not self.lacking


# --- [CAPTURES]


class Capture(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A still, a clip or one numbered frame, with its width and thickness in meters, its elevation in degrees and the conditions of its view."""

    file: Name
    view: View | None = None
    light: Light | None = None
    channel: Channel | None = None
    place: int = 0
    time: NonNegative | None = None
    index: int | None = None
    rate: Positive | None = None
    width: Positive | None = None
    thickness: Positive | None = None
    origin: tuple[Finite, Finite] | None = None
    elevation: Annotated[float, msgspec.Meta(ge=-90, le=90)] | None = None
    form: Form | None = None
    setting: Annotated[str, msgspec.Meta(max_length=32)] = ""


class Anchor(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A real original, untouched or with one thing taken away by a measured amount, which shows whether a judge sees the loss.

    `original` names the picture every step was made from, `loss` what was taken away, `amount` how much in its own
    unit, `difference` how far the step stands from the original in just noticeable differences, and `attributes` what the loss lowers.
    """

    original: Name
    loss: Name
    amount: str = ""
    difference: NonNegative = 0.0
    attributes: Annotated[frozenset[Attribute], msgspec.Meta(min_length=1)]


class Captures(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """The manifest a producer writes: one thing, its origin, every view of it and the manifest it stands beside."""

    name: Name
    medium: Medium
    provenance: Provenance
    captures: Annotated[tuple[Capture, ...], msgspec.Meta(min_length=1)]
    families: frozenset[str] = frozenset()
    reference: Name | None = None
    anchor: Anchor | None = None


class Evidence(msgspec.Struct, frozen=True, kw_only=True):
    """The native pictures acquired from one source, with what acquiring them found."""

    frames: tuple[tuple[Frame, Path], ...]
    identity: str
    provenance: Provenance
    captures: tuple[Capture, ...] = ()
    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
