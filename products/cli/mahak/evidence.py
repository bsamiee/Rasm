"""Captured sources, identity and physical settings for comparisons."""

from collections.abc import Mapping
from enum import auto, StrEnum
import hashlib
from pathlib import Path
from typing import Annotated

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Channel, Form, View
from rasm.records.fields import Finite, Name, NonNegative, Positive

# --- [TYPES] ----------------------------------------------------------------------------


class Route(StrEnum):
    """The producer whose output reached the comparison."""

    PICTURE = auto()
    PHOTOGRAPH = auto()
    SCAN = auto()
    MAPS = auto()
    CPU = auto()
    METAL = auto()
    BLENDER = auto()
    RHINO = auto()
    SWIFT = auto()
    EXCHANGE = auto()
    PRINT = auto()
    FILM = auto()
    EFFECT = auto()
    SCENE = auto()
    INTERFACE = auto()


class Provenance(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The origin of a capture and the conditions that identify the producer."""

    route: Route
    producer: str = ""
    revision: str = ""
    specimen: str = ""
    input: str = ""
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}

    @property
    def identified(self) -> bool:
        """Whether the ledger can identify the source and its renderer independently."""
        captured = self.route in {Route.PHOTOGRAPH, Route.SCAN}
        return (
            self.route not in {Route.PICTURE, Route.MAPS}
            and all(item.strip() for item in (self.producer, self.specimen, self.output_transform, self.input))
            and (captured or bool(self.revision.strip() and self.renderer.strip()))
        )


class Capture(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A still, video or numbered frame, and the conditions in which it was captured."""

    file: Name
    view: View | None = None
    light: Light | None = None
    channel: Channel | None = None
    place: int = 0
    time: NonNegative | None = None
    index: int | None = None
    rate: Positive | None = None
    width: Positive | None = None
    origin: tuple[Finite, Finite] | None = None
    elevation: Annotated[float, msgspec.Meta(ge=-90, le=90)] | None = None
    form: Form | None = None
    setting: Annotated[str, msgspec.Meta(max_length=32)] = ""


class Anchor(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """One independently settled assessment of the same evidence."""

    source: Name
    values: Mapping[Attribute, Annotated[float, msgspec.Meta(ge=1, le=10)]]


class Pictures(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """A named set of views with the capture conditions supplied by its producer."""

    name: Name
    kind: Medium
    provenance: Provenance
    captures: Annotated[tuple[Capture, ...], msgspec.Meta(min_length=1)]
    families: frozenset[str] = frozenset()
    anchor: Anchor | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def digest(*parts: bytes | str | Path) -> str:
    """Identifies an ordered collection by the bytes of each part."""

    def fingerprint(part: bytes | str | Path, /) -> bytes:
        match part:
            case Path():
                with part.open("rb") as stream:
                    return hashlib.file_digest(stream, "sha256").digest()
            case _:
                return hashlib.sha256(part.encode() if isinstance(part, str) else part).digest()

    return hashlib.sha256(b"".join(map(fingerprint, parts))).hexdigest()[:24]


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
