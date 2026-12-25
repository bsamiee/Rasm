"""Dated loads of water and salt that pass between surfaces as named attributes."""

from collections.abc import Callable, Mapping
from enum import IntEnum
from functools import reduce
from typing import Annotated, get_args, get_type_hints, Self, TYPE_CHECKING

import bpy
import msgspec

from rasm.materials.weathering.attributes import geometry_attribute
from rasm.nodes.expressions.choices import compare
from rasm.nodes.expressions.terms import boolean_math, Expr, Term
from rasm.nodes.geometry.fields import column, stored
from rasm.nodes.geometry.meshes import selected

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Fate(IntEnum):
    """What became of a packet: on its receiver, on a blocker, past the modeled reach, or still at its outlet."""

    LANDED = 0
    BLOCKED = 1
    LOST = 2
    RELEASED = 3


class Load(msgspec.Struct, frozen=True):
    """Water in cubic meters with the salt it carries in kilograms, or both per second."""

    water: Expr
    salt: Expr

    def each(self, apply: Callable[[Expr], Expr], /) -> "Load":
        """Applies one operation to water and salt."""
        return Load(apply(self.water), apply(self.salt))

    def __add__(self, other: "Load", /) -> "Load":
        """Sums two loads."""
        return Load(self.water + other.water, self.salt + other.salt)


class Packet(msgspec.Struct, frozen=True, kw_only=True):
    """Load dated by its start and duration in seconds, with its launch in meters per second and its place on arrival."""

    fate: Expr
    face: Expr
    load: Load
    start: Expr
    duration: Expr
    launch: Expr

    @classmethod
    def read(cls, prefix: Term, /) -> "Packet":
        """Reads the packets stored under a prefix."""
        integer, scalar, vector = bpy.types.NodeSocketInt, bpy.types.NodeSocketFloat, bpy.types.NodeSocketVector
        fate, face = (event_value(prefix, name, integer) for name in ("fate", "face"))
        water, salt, start, duration = (event_value(prefix, name, scalar) for name in ("water", "salt", "start", "duration"))
        return cls(fate=fate, face=face, load=Load(water, salt), start=start, duration=duration, launch=event_value(prefix, "launch", vector))

    def published(self, points: Expr, prefix: Term, /) -> Expr:
        """Stores the packet of each point under a prefix."""
        fields = {"fate": self.fate, "face": self.face, "water": self.load.water, "salt": self.load.salt, "start": self.start, "duration": self.duration, "launch": self.launch}
        return published(points, prefix, fields, domain="POINT")

    def waiting(self, geometry: Expr, prefix: Term, fate: Fate, /) -> Expr:
        """Selects the packets of one fate that hold water among the points of a geometry."""
        cloud = Expr.of(bpy.types.GeometryNodeSeparateComponents, geometry, socket="Point Cloud", socket_type=bpy.types.NodeSocketGeometry)
        present = boolean_math("AND", compare("NOT_EQUAL", prefix, ""), self.load.water > 0.0)
        return selected(cloud, boolean_math("AND", present, compare("EQUAL", self.fate, fate.value)))


class Exposed(msgspec.Struct, frozen=True, kw_only=True):
    """What transport leaves on a face: depths in meters, loadings in kilograms per square meter, seconds of contact and speed in meters per second."""

    area: Annotated[Expr, bpy.types.NodeSocketFloat]
    film: Annotated[Expr, bpy.types.NodeSocketFloat]
    pinned: Annotated[Expr, bpy.types.NodeSocketFloat]
    absorbed: Annotated[Expr, bpy.types.NodeSocketFloat]
    pore_water: Annotated[Expr, bpy.types.NodeSocketFloat]
    dissolved: Annotated[Expr, bpy.types.NodeSocketFloat]
    residue: Annotated[Expr, bpy.types.NodeSocketFloat]
    pore_solute: Annotated[Expr, bpy.types.NodeSocketFloat]
    contact: Annotated[Expr, bpy.types.NodeSocketFloat]
    direction: Annotated[Expr, bpy.types.NodeSocketVector]
    velocity: Annotated[Expr, bpy.types.NodeSocketFloat]
    received_water: Annotated[Expr, bpy.types.NodeSocketFloat]
    received_solute: Annotated[Expr, bpy.types.NodeSocketFloat]
    evaporated_water: Annotated[Expr, bpy.types.NodeSocketFloat]

    @classmethod
    def read(cls, field: Callable[[str, type[bpy.types.NodeSocket]], Expr], /) -> Self:
        """Reads every field by name and socket type, whichever tree the reader works in."""
        return cls(**{name: field(name, get_args(kind)[1]) for name, kind in get_type_hints(cls, include_extras=True).items()})

    @classmethod
    def shaded(cls, prefix: str, /) -> Self:
        """Reads the fields stored under a prefix in a shader, zero where a mesh lacks them."""
        return cls.read(lambda name, kind: geometry_attribute(f"{prefix}_{name}", kind))


# --- [OPERATIONS] -----------------------------------------------------------------------


def prefixed(prefix: Term, suffix: str, /) -> Expr:
    """Joins an attribute prefix and field name within a node tree."""
    string = bpy.types.NodeSocketString
    text = f"{prefix}_{suffix}" if isinstance(prefix, str) else suffix
    word = Expr(kind=bpy.types.FunctionNodeInputString, members={"string": text}, socket="String", socket_type=string)
    return word if isinstance(prefix, str) else Expr(kind=bpy.types.GeometryNodeStringJoin, inputs=(("Delimiter", "_"), ("Strings", prefix), ("Strings", word)), socket="String", socket_type=string)


def event_value(prefix: Term, field: str, socket: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /) -> Expr:
    """Reads a field stored under a prefix."""
    return column(prefixed(prefix, field), socket)


def published(geometry: Expr, prefix: Term, fields: Mapping[str, Expr], /, *, domain: "rna_enums.AttributeDomainItems") -> Expr:
    """Stores fields under one prefix on a geometry domain."""
    return reduce(lambda held, field: stored(held, prefixed(prefix, field[0]), field[1], domain=domain), fields.items(), geometry)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exposed", "Fate", "Load", "Packet", "event_value", "published"]
