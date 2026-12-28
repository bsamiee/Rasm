"""Gels, setups and distributions by name, and setups a person saved."""

from collections.abc import Mapping
from enum import auto, StrEnum
from pathlib import Path
from types import MappingProxyType
from typing import Final

from expression.extra.result import catch
import msgspec

from rasm.lighting_design.references.distributions import ReferenceDistribution
from rasm.lighting_design.references.document import LOOKS, named_looks, read_look, record
from rasm.lighting_design.references.setups import Gel, ReferenceLighting
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import atomic_write, read_bytes

# --- [TYPES] ----------------------------------------------------------------------------


class ReferenceFamily(StrEnum):
    """Lighting reference family."""

    STUDIO = auto()
    SKY = auto()
    PORTRAIT = auto()
    CINEMATIC = auto()
    ENVIRONMENT = auto()


# --- [OPERATIONS] -----------------------------------------------------------------------


def read_setup(path: Path, /) -> Outcome[tuple[str, ReferenceLighting]]:
    """Reads a saved setup with its name, from a file that holds the setup alone and is named for it, or one that holds `Name` beside the setup in `Value`."""

    def named(saved: object) -> Outcome[tuple[str, ReferenceLighting]]:
        match saved:
            case {"Name": str(name), "Value": look}:
                return read_look(ReferenceLighting, look).map(lambda lighting: (name, lighting))
            case _:
                return read_look(ReferenceLighting, saved).map(lambda lighting: (path.stem, lighting))

    return read_bytes(path).bind(lambda data: catch(msgspec.json.decode, exception=msgspec.DecodeError)(data).map_error(lambda error: Fault.of(Reason.UNREADABLE, path, error))).bind(named)


def write_setup(path: Path, lighting: ReferenceLighting, /) -> Outcome[Path]:
    """Writes a setup every host opens, under the name of its file."""
    return atomic_write(path, msgspec.json.format(msgspec.json.encode(lighting), indent=4))


# --- [VALUES] ---------------------------------------------------------------------------

GELS: Final[Mapping[str, Gel]] = MappingProxyType(named_looks(Gel))
REFERENCES: Final[Mapping[str, tuple[ReferenceFamily, ReferenceLighting]]] = MappingProxyType({
    title: (msgspec.convert(look["family"], ReferenceFamily), lighting)
    for (title, lighting), look in zip(named_looks(ReferenceLighting).items(), LOOKS[record(ReferenceLighting)].values(), strict=True)
})
DISTRIBUTIONS: Final[Mapping[str, ReferenceDistribution]] = MappingProxyType(named_looks(ReferenceDistribution))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DISTRIBUTIONS", "GELS", "REFERENCES", "ReferenceFamily", "read_setup", "write_setup"]
