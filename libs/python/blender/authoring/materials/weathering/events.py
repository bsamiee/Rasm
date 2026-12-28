"""Loads of water and salt that cross the edges between faces, and pass between surfaces as attributes under one prefix."""

from collections.abc import Callable, Mapping
from enum import auto, IntEnum
from functools import reduce
from typing import Annotated, Final, Self, TYPE_CHECKING

import bpy
import msgspec.structs

from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.matrices import invert_matrix, transform_direction
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math
from rasm.nodes.geometry.attributes import capture_attribute, INDEX, named_attribute
from rasm.nodes.geometry.meshes import EdgeFaces, next_edge_value

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

ZERO: Final = math("ADD", 0.0, 0.0)
_ATTRIBUTE_OUTPUTS: Final[Mapping[type[bpy.types.NodeSocket], str]] = {bpy.types.NodeSocketFloat: "Fac", bpy.types.NodeSocketVector: "Vector", bpy.types.NodeSocketColor: "Color"}

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ATTRIBUTES]


class Stored(msgspec.Struct, frozen=True, kw_only=True):
    """Record whose fields are attributes under one prefix, numbers unless their type names another socket."""

    @classmethod
    def read(cls, field: Callable[[str, type[bpy.types.NodeSocket]], Expr], /) -> Self:
        """Reads every field by name and socket type, whichever tree the reader works in."""
        return cls(**{held.name: field(held.name, next(iter(getattr(held.type, "__metadata__", ())), bpy.types.NodeSocketFloat)) for held in msgspec.structs.fields(cls)})

    @classmethod
    def under(cls, prefix: Input, /) -> Self:
        """Reads the fields stored under a prefix in the receiving geometry context."""
        return cls.read(lambda name, kind: named_attribute(prefixed(prefix, name), kind))

    @classmethod
    def shaded(cls, prefix: str, /) -> Self:
        """Reads the fields stored under a prefix in a shader, zero where a mesh lacks them."""
        return cls.read(lambda name, kind: geometry_attribute(f"{prefix}_{name}", kind))

    def published(self, geometry: Expr, prefix: Input, domain: "rna_enums.AttributeDomainItems", /) -> Expr:
        """Stores the fields under a prefix on a geometry domain."""
        return reduce(
            lambda held, field: Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, held, None, prefixed(prefix, field[0]), field[1], domain=domain), msgspec.structs.asdict(self).items(), geometry
        )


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
    launch: Annotated[Expr, bpy.types.NodeSocketVector] = combine_xyz()
    fate: Annotated[Expr, bpy.types.NodeSocketInt] = Expr.of(bpy.types.FunctionNodeInputInt, members={"integer": Fate.RELEASED.value}, socket_type=bpy.types.NodeSocketInt)
    face: Annotated[Expr, bpy.types.NodeSocketInt] = Expr.of(bpy.types.FunctionNodeInputInt, socket_type=bpy.types.NodeSocketInt)

    @classmethod
    def arriving(cls, geometry: Input, prefix: Input, fate: Fate, /) -> tuple[Expr, Self]:
        """Selects the points of a geometry whose packets under a prefix met one fate, and reads those packets."""
        packet, cloud = cls.under(prefix), Expr.of(bpy.types.GeometryNodeSeparateComponents, geometry, socket="Point Cloud", socket_type=bpy.types.NodeSocketGeometry)
        return Expr.of(bpy.types.GeometryNodeSeparateGeometry, cloud, compare("EQUAL", packet.fate, fate.value)), packet


class Received(Stored, frozen=True, kw_only=True):
    """Water in meters and salt in kilograms per square meter that reached a face in an interval."""

    received_water: Expr = ZERO
    received_solute: Expr = ZERO


class Contents(Received, frozen=True, kw_only=True):
    """What a face holds: depths in meters, loadings in kilograms per square meter, seconds of contact, flow in meters per second and water dried in meters."""

    film: Expr
    pore_water: Expr
    dissolved: Expr
    residue: Expr
    pore_solute: Expr
    contact: Expr
    direction: Annotated[Expr, bpy.types.NodeSocketVector] = combine_xyz()
    velocity: Expr = ZERO
    evaporated_water: Expr = ZERO


class Exposed(Contents, frozen=True, kw_only=True):
    """Contents that transport leaves on a face, with its area in square meters, the immobile part of its film and the filled share of its pores."""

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
    def captured(cls, mesh: Input, chart: Input, /) -> tuple[Expr, "Crossing"]:
        """Finds the face beside each corner's edge and the corner it meets there, shared where both faces lie in one chart."""
        edges = EdgeFaces.of(chart)
        forward = compare("EQUAL", INDEX, next_edge_value(edges.first))
        beside, opposite = (switch(forward, next_edge_value(before), next_edge_value(after)) for before, after in ((edges.left, edges.right), (edges.first, edges.second)))
        return capture_attribute(mesh, "CORNER", cls(beside=beside, opposite=opposite, shared=next_edge_value(edges.shared), boundary=next_edge_value(edges.boundary)))

    def facing(self, value: Input, /) -> Expr:
        """Reads a face field on the other side."""
        return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, self.beside, domain="FACE")

    def across(self, value: Input, /) -> Expr:
        """Reads a corner field as the face on the other side states it."""
        return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, self.opposite, domain="CORNER")

    def net(self, leaving: Expr, /) -> Expr:
        """Takes what enters over shared edges from what leaves, so whatever one face gives another receives."""
        return leaving - self.shared * self.across(leaving)


# --- [OPERATIONS] -----------------------------------------------------------------------


def geometry_attribute(name: str, kind: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /) -> Expr:
    """Reads a geometry attribute as the socket type it feeds, zero where the geometry lacks it."""
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": "GEOMETRY", "attribute_name": name}, socket=_ATTRIBUTE_OUTPUTS[kind], socket_type=kind)


def placed_normal(frame: Expr, socket: str = "True Normal", /) -> Expr:
    """Carries the normal of the geometry through a frame, whose change of area over that of volume is its length."""
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket=socket, socket_type=bpy.types.NodeSocketVector)
    return transform_direction(normal, Expr.of(bpy.types.FunctionNodeTransposeMatrix, invert_matrix(frame), socket_type=bpy.types.NodeSocketMatrix))


def prefixed(prefix: Input, suffix: str, /) -> Expr:
    """Joins an attribute prefix and field name within a node tree."""
    string = bpy.types.NodeSocketString
    text = f"{prefix}_{suffix}" if isinstance(prefix, str) else suffix
    word = Expr(kind=bpy.types.FunctionNodeInputString, members={"string": text}, socket="String", socket_type=string)
    return word if isinstance(prefix, str) else Expr(kind=bpy.types.GeometryNodeStringJoin, inputs=(("Delimiter", "_"), ("Strings", prefix), ("Strings", word)), socket="String", socket_type=string)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
