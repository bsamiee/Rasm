"""Texture and shading nodes as records of their settings and inputs, each input a value or an expression."""

from collections.abc import Mapping
from itertools import starmap
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import Error, Ok
import msgspec
import numpy

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions.values import combine_xyz, Expr, Input
from rasm.nodes.interfaces.items import ItemCollection, SocketItem, SocketItems
from rasm.nodes.interfaces.sockets import NodeInput, Socket
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

COMPOSITE_OUTPUTS: Final[Mapping[str | int, type[bpy.types.NodeSocket]]] = MappingProxyType({
    "Color": bpy.types.NodeSocketColor,
    **dict.fromkeys(("Hit Normal", "Hit Position", "Normal", "Position"), bpy.types.NodeSocketVector),
})
"""Outputs of these nodes that hold more than a number, stated as a graph may be built while Blender registers extensions, when no node can be read."""
SPACES: Final = frozenset({"1D", "2D", "3D", "4D"})

# --- [TYPES] ----------------------------------------------------------------------------

type Number = Input[float] | None
type Direction = Input[tuple[float, float, float]] | None


class NodeRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Settings and inputs of one node: a field Blender declares as a property of the node sets it, any other names an input by its display name, and None leaves the node its own value."""

    kind: ClassVar[type[bpy.types.Node]]
    coordinates: ClassVar[tuple[str, ...]] = ("Vector", "W")
    result: ClassVar[str | int] = 0

    @property
    def sockets(self) -> tuple[Socket, ...]:
        """Group sockets of every input field by field name, each declared as the node declares its input."""
        return tuple(
            Socket(key=field, kind=NodeInput(node=self.kind, input=bpy.path.display_name(field)), default_value=None if isinstance(value, msgspec.Struct) else value)
            for field, value in msgspec.structs.asdict(self).items()
            if field not in self.kind.bl_rna.properties
        )

    def settled(self) -> Outcome[Self]:
        """Returns the record with every input left to the node at the value Blender gives it, one that reads a normal or coordinates while nothing is linked staying open."""
        silent = {socket.key: source for socket in self.sockets if getattr(self, socket.key) is None for source in socket.source.to_list()}
        declared = accumulated(source.declared().map(lambda socket: (field, socket.default_value if socket.default_input is None else None)) for field, source in silent.items())
        return declared.map(lambda values: msgspec.structs.replace(self, **dict(values)))

    def node(self, *operands: Input, socket: str | int | None = None, socket_type: type[bpy.types.NodeSocket] | None = None) -> Expr:
        """Builds the node over its coordinates and stated fields, the reconciler leaving sockets the members disable unlinked."""
        rna, read = self.kind.bl_rna.properties, self.result if socket is None else socket
        stated = {field: value for field, value in msgspec.structs.asdict(self).items() if value is not None}
        given = (*zip(self.coordinates, operands), *((bpy.path.display_name(field), value) for field, value in stated.items() if field not in rna))
        members, inputs = {field: value for field, value in stated.items() if field in rna}, tuple((address, term) for address, term in given if term is not None)
        return Expr(kind=self.kind, inputs=inputs, members=members, socket=read, socket_type=socket_type or COMPOSITE_OUTPUTS.get(read, bpy.types.NodeSocketFloat))


# --- [TEXTURES]


class Texture(NodeRecord, frozen=True, kw_only=True, tag=True):
    """Texture node read at a point in space. Stored under the name of its class, so a field can take one of several."""

    @property
    def dimensions(self) -> str:
        """Space the texture varies over, `1D` to `4D`, by the setting that states it."""
        return next((value for value in msgspec.structs.astuple(self) if isinstance(value, str) and value in SPACES), "3D")

    def evolving(self, point: Expr, time: Input[float], /, *, socket: str | int | None = None, socket_type: type[bpy.types.NodeSocket] | None = None) -> Expr:
        """Builds the node at a point evolving over time, along W where the texture reads one and along Z where it reads three axes."""
        match self.dimensions:
            case "1D":
                operands: tuple[Input, ...] = (None, point["X"])
            case "2D":
                operands = (point,)
            case "4D":
                operands = (point, time)
            case _:
                operands = (point + combine_xyz(z=time),)
        return self.node(*operands, socket=socket, socket_type=socket_type)


class Noise(Texture, frozen=True, kw_only=True):
    """Noise Texture node: distorted fractal Perlin noise."""

    kind = bpy.types.ShaderNodeTexNoise
    noise_dimensions: Annotated[str, Descriptor.of(kind, "noise_dimensions", bpy.types.EnumProperty)] = "3D"
    noise_type: Annotated[str, Descriptor.of(kind, "noise_type", bpy.types.EnumProperty)] = "FBM"
    normalize: bool = True
    scale: Number = None
    detail: Number = None
    roughness: Number = None
    lacunarity: Number = None
    offset: Number = None
    gain: Number = None
    distortion: Number = None


class Voronoi(Texture, frozen=True, kw_only=True):
    """Voronoi Texture node: fractal cellular distances, colors, and feature points."""

    kind = bpy.types.ShaderNodeTexVoronoi
    voronoi_dimensions: Annotated[str, Descriptor.of(kind, "voronoi_dimensions", bpy.types.EnumProperty)] = "3D"
    feature: Annotated[str, Descriptor.of(kind, "feature", bpy.types.EnumProperty)] = "F1"
    distance: Annotated[str, Descriptor.of(kind, "distance", bpy.types.EnumProperty)] = "EUCLIDEAN"
    normalize: bool = False
    scale: Number = None
    detail: Number = None
    roughness: Number = None
    lacunarity: Number = None
    smoothness: Number = None
    exponent: Number = None
    randomness: Number = None

    def color_bounds(self) -> Outcome[tuple[float, float]]:
        """Returns [0, 1] for finite CPU Geometry Nodes colors in 1D with zero detail or roughness in F1, F2, or Smooth F1 with nonpositive smoothing."""

        def bounded(held: Self) -> bool:
            sharp = held.feature in {"F1", "F2"} or (held.feature == "SMOOTH_F1" and isinstance(held.smoothness, float) and held.smoothness <= 0.0)
            return held.voronoi_dimensions == "1D" and 0.0 in {held.detail, held.roughness} and sharp

        return self.settled().filter_with(bounded, lambda _: Fault.of(Reason.OUTSIDE, type(self), self, member="finite output bounds")).map(lambda _: (0.0, 1.0))


class Wave(Texture, frozen=True, kw_only=True):
    """Wave Texture node: bands or rings of a periodic profile, distorted by fractal noise."""

    kind = bpy.types.ShaderNodeTexWave
    coordinates = ("Vector",)
    result = "Factor"
    wave_type: Annotated[str, Descriptor.of(kind, "wave_type", bpy.types.EnumProperty)] = "BANDS"
    bands_direction: Annotated[str, Descriptor.of(kind, "bands_direction", bpy.types.EnumProperty)] = "X"
    rings_direction: Annotated[str, Descriptor.of(kind, "rings_direction", bpy.types.EnumProperty)] = "X"
    wave_profile: Annotated[str, Descriptor.of(kind, "wave_profile", bpy.types.EnumProperty)] = "SIN"
    scale: Number = None
    distortion: Number = None
    detail: Number = None
    detail_scale: Number = None
    detail_roughness: Number = None
    phase_offset: Number = None


class Magic(Texture, frozen=True, kw_only=True):
    """Magic Texture node: nested trigonometric turbulence."""

    kind = bpy.types.ShaderNodeTexMagic
    coordinates = ("Vector",)
    result = "Factor"
    turbulence_depth: int | None = None
    scale: Number = None
    distortion: Number = None


class Gabor(Texture, frozen=True, kw_only=True):
    """Gabor Texture node: sparse oscillations sharing a frequency and an orientation, read as `Value`, `Phase` or `Intensity`."""

    kind = bpy.types.ShaderNodeTexGabor
    coordinates = ("Vector",)
    gabor_type: Annotated[str, Descriptor.of(kind, "gabor_type", bpy.types.EnumProperty)] = "2D"
    scale: Number = None
    frequency: Number = None
    anisotropy: Number = None
    orientation_2d: Number = None
    orientation_3d: Direction = None


class WhiteNoise(Texture, frozen=True, kw_only=True):
    """White Noise Texture node: a uniform value and color hashed from the coordinates themselves."""

    kind = bpy.types.ShaderNodeTexWhiteNoise
    noise_dimensions: Annotated[str, Descriptor.of(kind, "noise_dimensions", bpy.types.EnumProperty)] = "3D"


# --- [SURROUNDINGS]


class AmbientOcclusion(NodeRecord, frozen=True, kw_only=True):
    """Ambient Occlusion node: openness to the sky within a distance, or thickness when it looks inside. Fully open while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeAmbientOcclusion
    coordinates = ()
    result = "AO"
    samples: int | None = None
    inside: bool = False
    only_local: bool = False
    distance: Number = None
    normal: Direction = None


class Bevel(NodeRecord, frozen=True, kw_only=True):
    """Bevel node: the normal of edges rounded to a radius. Unchanged while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeBevel
    coordinates = ()
    result = "Normal"
    samples: int | None = None
    radius: Number = None
    normal: Direction = None


class Raycast(NodeRecord, frozen=True, kw_only=True):
    """Raycast node from a position along a direction, read as `Is Hit`, `Self Hit`, `Hit Distance`, `Hit Position` or `Hit Normal`. No hit while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeRaycast
    coordinates = ("Position", "Direction")
    result = "Is Hit"
    only_local: bool = False
    length: Number = None

    def sampled(self, attributes: Mapping[str, type[bpy.types.NodeSocket]], *operands: Input) -> tuple[Expr, Mapping[str, Expr]]:
        """Casts the ray and returns it beside each named attribute of the surface it hits, zero without a hit and throughout EEVEE."""
        section = ItemCollection.SAMPLE
        ports = tuple(starmap(SocketItem, attributes.items()))
        ray = self.node(*operands)
        names = ((section.address(port), port.name) for port in ports)
        cast = msgspec.structs.replace(ray, inputs=(*ray.inputs, *names), content=SocketItems.of(section, ports))
        return cast, {port.name: cast.at(section.address(port), port.kind) for port in ports}


# --- [RANGES]


class MapRange(NodeRecord, frozen=True, kw_only=True):
    """Map Range node over floats, read at `Result`, the first enabled output."""

    kind = bpy.types.ShaderNodeMapRange
    coordinates = ("Value",)
    interpolation_type: Annotated[str, Descriptor.of(kind, "interpolation_type", bpy.types.EnumProperty)] = "LINEAR"
    clamp: bool = True
    from_min: Number = None
    from_max: Number = None
    to_min: Number = None
    to_max: Number = None
    steps: Number = None

    def bounds(self) -> Outcome[tuple[float, float]]:
        """Encloses finite CPU Geometry Nodes outputs of record settings, widened by the binary32 rounding of their targets and steps."""
        limits = numpy.finfo(numpy.float32)
        roundings = {"SMOOTHSTEP": 5.0, "SMOOTHERSTEP": 15.0}.get(self.interpolation_type, 1.0 if self.clamp else numpy.inf)

        def enclosed(held: Self) -> Outcome[tuple[float, float]]:
            match held.to_min, held.to_max:
                case float() | int() as a, float() | int() as b if (reach := abs(a) + abs(b)) * roundings <= limits.max:
                    slack = float(reach * roundings * limits.eps + limits.tiny)
                    return Ok((min(a, b) - slack, max(a, b) + slack))
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, type(self), self, member="finite output bounds"))

        return self.settled().bind(enclosed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AmbientOcclusion", "Bevel", "Gabor", "Magic", "MapRange", "NodeRecord", "Noise", "Raycast", "Texture", "Voronoi", "Wave", "WhiteNoise"]
