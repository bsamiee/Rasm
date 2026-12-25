"""Loads of water and salt that cross the edges between faces, and pass between surfaces as attributes under one prefix."""

from collections.abc import Callable
from enum import auto, IntEnum
from functools import reduce
from typing import Annotated, Final, Self, TYPE_CHECKING

import bpy
import msgspec.structs

from rasm.materials.weathering.attributes import geometry_attribute
from rasm.nodes.expressions.choices import compare, switched
from rasm.nodes.expressions.terms import Expr, math, Term, xyz
from rasm.nodes.geometry.fields import at_index, capture, column, INDEX, stored
from rasm.nodes.geometry.meshes import EdgeFaces, on_corner, selected

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

ZERO: Final = math("ADD", 0.0, 0.0)

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ATTRIBUTES]


class Stored(msgspec.Struct, frozen=True, kw_only=True):
    """Record whose fields are attributes under one prefix, numbers unless their type names another socket."""

    @classmethod
    def read(cls, field: Callable[[str, type[bpy.types.NodeSocket]], Expr], /) -> Self:
        """Reads every field by name and socket type, whichever tree the reader works in."""
        return cls(**{held.name: field(held.name, next(iter(getattr(held.type, "__metadata__", ())), bpy.types.NodeSocketFloat)) for held in msgspec.structs.fields(cls)})

    @classmethod
    def under(cls, prefix: Term, /) -> Self:
        """Reads the fields stored under a prefix in the receiving geometry context."""
        return cls.read(lambda name, kind: column(prefixed(prefix, name), kind))

    @classmethod
    def shaded(cls, prefix: str, /) -> Self:
        """Reads the fields stored under a prefix in a shader, zero where a mesh lacks them."""
        return cls.read(lambda name, kind: geometry_attribute(f"{prefix}_{name}", kind))

    def published(self, geometry: Expr, prefix: Term, domain: "rna_enums.AttributeDomainItems", /) -> Expr:
        """Stores the fields under a prefix on a geometry domain."""
        return reduce(lambda held, field: stored(held, prefixed(prefix, field[0]), field[1], domain=domain), msgspec.structs.asdict(self).items(), geometry)


# --- [LOADS]


class Load(Stored, frozen=True, kw_only=True):
    """Water in cubic meters with the salt it carries in kilograms, or both per second or per square meter."""

    water: Expr
    salt: Expr

    def each(self, apply: Callable[[Expr], Expr], /) -> "Load":
        """Applies one operation to water and salt."""
        return Load(water=apply(self.water), salt=apply(self.salt))


class Fate(IntEnum):
    """What became of a packet: on its receiver, on a blocker, past the modeled reach, or still at its outlet."""

    LANDED = auto()
    BLOCKED = auto()
    LOST = auto()
    RELEASED = auto()


class Packet(Load, frozen=True, kw_only=True):
    """Load with its share of the whole release, start and duration in seconds, launch in meters per second, and the face it landed on."""

    share: Expr = ZERO
    start: Expr = ZERO
    duration: Expr = ZERO
    launch: Annotated[Expr, bpy.types.NodeSocketVector] = xyz()
    fate: Annotated[Expr, bpy.types.NodeSocketInt] = Expr.of(bpy.types.FunctionNodeInputInt, members={"integer": Fate.RELEASED.value}, socket_type=bpy.types.NodeSocketInt)
    face: Annotated[Expr, bpy.types.NodeSocketInt] = Expr.of(bpy.types.FunctionNodeInputInt, socket_type=bpy.types.NodeSocketInt)

    @classmethod
    def arriving(cls, geometry: Term, prefix: Term, fate: Fate, /) -> tuple[Expr, Self]:
        """Selects the points of a geometry whose packets under a prefix met one fate, and reads those packets."""
        packet, cloud = cls.under(prefix), Expr.of(bpy.types.GeometryNodeSeparateComponents, geometry, socket="Point Cloud", socket_type=bpy.types.NodeSocketGeometry)
        return selected(cloud, compare("EQUAL", packet.fate, fate.value)), packet


class Received(Stored, frozen=True, kw_only=True):
    """Water in meters and salt in kilograms per square meter that reached a face in an interval."""

    received_water: Expr = ZERO
    received_solute: Expr = ZERO


class Stock(Received, frozen=True, kw_only=True):
    """What a face holds: depths in meters, loadings in kilograms per square meter, seconds of contact, flow in meters per second and water dried in meters."""

    film: Expr
    pore_water: Expr
    dissolved: Expr
    residue: Expr
    pore_solute: Expr
    contact: Expr
    direction: Annotated[Expr, bpy.types.NodeSocketVector] = xyz()
    velocity: Expr = ZERO
    evaporated_water: Expr = ZERO


class Exposed(Stock, frozen=True, kw_only=True):
    """Stock that transport leaves on a face, with its area in square meters, the immobile part of its film and the filled share of its pores."""

    area: Expr
    pinned: Expr
    absorbed: Expr


# --- [EDGES]


class Crossing(msgspec.Struct, frozen=True, kw_only=True):
    """Way out of a face over the edge that follows each of its corners."""

    beside: Expr
    opposite: Expr
    shared: Expr
    boundary: Expr

    @classmethod
    def captured(cls, mesh: Term, chart: Term, /) -> tuple[Expr, "Crossing"]:
        """Finds the face beside each corner's edge and the corner it meets there, shared where both faces lie in one chart."""
        edges = EdgeFaces.of(chart)
        forward = compare("EQUAL", INDEX, on_corner(edges.first))
        beside, opposite = (switched(forward, on_corner(before), on_corner(after)) for before, after in ((edges.left, edges.right), (edges.first, edges.second)))
        return capture(mesh, "CORNER", cls(beside=beside, opposite=opposite, shared=on_corner(edges.shared), boundary=on_corner(edges.boundary)))

    def facing(self, value: Term, /) -> Expr:
        """Reads a face field on the other side."""
        return at_index(value, "FACE", self.beside)

    def across(self, value: Term, /) -> Expr:
        """Reads a corner field as the face on the other side states it."""
        return at_index(value, "CORNER", self.opposite)

    def net(self, leaving: Expr, /) -> Expr:
        """Takes what enters over shared edges from what leaves, so whatever one face gives another receives."""
        return leaving - self.shared * self.across(leaving)


# --- [OPERATIONS] -----------------------------------------------------------------------


def prefixed(prefix: Term, suffix: str, /) -> Expr:
    """Joins an attribute prefix and field name within a node tree."""
    string = bpy.types.NodeSocketString
    text = f"{prefix}_{suffix}" if isinstance(prefix, str) else suffix
    word = Expr(kind=bpy.types.FunctionNodeInputString, members={"string": text}, socket="String", socket_type=string)
    return word if isinstance(prefix, str) else Expr(kind=bpy.types.GeometryNodeStringJoin, inputs=(("Delimiter", "_"), ("Strings", prefix), ("Strings", word)), socket="String", socket_type=string)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Crossing", "Exposed", "Fate", "Load", "Packet", "Received", "Stock", "Stored"]
