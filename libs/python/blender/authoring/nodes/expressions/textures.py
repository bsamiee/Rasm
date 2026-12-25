"""Nodes stated as records of native settings and inputs, each input a number or an expression."""

from collections.abc import Mapping
from itertools import starmap
from typing import Annotated, ClassVar, Self

import bpy
from expression import Error, Ok, Some
import msgspec
import numpy

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions.regions import project_sockets, wire_sockets
from rasm.nodes.expressions.terms import Expr, Input, output_shape, Scalar, Term, xyz
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.stock import resolve_stocks, StockInput
from rasm.nodes.interfaces.zones import SocketItem, ZoneItems, ZoneSection
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Texture = Noise | Voronoi | Wave | Magic | Gabor | WhiteNoise
type Number = Input[float] | None
type Direction = Input[tuple[float, float, float]] | None


class StockNode(msgspec.Struct, frozen=True, kw_only=True):
    """Stated values of one stock node: fields its RNA declares hold host identifiers, every other field the input its display name names, None leaving the node its own value."""

    kind: ClassVar[type[bpy.types.Node]]
    coordinates: ClassVar[tuple[str, ...]] = ("Vector", "W")
    result: ClassVar[str | int] = 0

    @property
    def sockets(self) -> tuple[Socket, ...]:
        """Group sockets of every input field by field name, each declared as the stock node declares its input."""
        return tuple(
            Socket(key=field, kind=StockInput(node=self.kind, input=bpy.path.display_name(field)), default_value=None if isinstance(value, msgspec.Struct) else value)
            for field, value in msgspec.structs.asdict(self).items()
            if field not in self.kind.bl_rna.properties
        )

    def settled(self) -> Outcome[Self]:
        """Returns the record with every input left to the node at the value Blender gives it."""
        silent = {socket.key: stock for socket in self.sockets if getattr(self, socket.key) is None for stock in socket.stock.to_list()}
        return resolve_stocks(silent.values()).map(lambda specs: msgspec.structs.replace(self, **{field: specs[stock].default_value for field, stock in silent.items()}))

    def node(self, *operands: Term, socket: str | int | None = None, socket_type: type[bpy.types.NodeSocket] | None = None) -> Expr:
        """Builds the node over its coordinates and stated fields, the reconciler leaving sockets the members disable unlinked."""
        rna, read = self.kind.bl_rna.properties, self.result if socket is None else socket
        stated = {field: value for field, value in msgspec.structs.asdict(self).items() if value is not None}
        inputs = (*zip(self.coordinates, operands), *((bpy.path.display_name(field), value) for field, value in stated.items() if field not in rna))
        return Expr(
            kind=self.kind,
            inputs=tuple((address, term) for address, term in inputs if term is not None),
            members={field: value for field, value in stated.items() if field in rna},
            socket=read,
            socket_type=socket_type or output_shape(self.kind, read),
        )


# --- [TEXTURES]


class Noise(StockNode, frozen=True, kw_only=True):
    """Noise Texture node: distorted fractal Perlin noise."""

    kind = bpy.types.ShaderNodeTexNoise
    noise_dimensions: Annotated[str, Descriptor.of(kind, ("noise_dimensions",), bpy.types.EnumProperty)] = "3D"
    noise_type: Annotated[str, Descriptor.of(kind, ("noise_type",), bpy.types.EnumProperty)] = "FBM"
    normalize: bool = True
    scale: Number = None
    detail: Number = None
    roughness: Number = None
    lacunarity: Number = None
    offset: Number = None
    gain: Number = None
    distortion: Number = None


class Voronoi(StockNode, frozen=True, kw_only=True):
    """Voronoi Texture node: fractal cellular distances, colors, and feature points."""

    kind = bpy.types.ShaderNodeTexVoronoi
    voronoi_dimensions: Annotated[str, Descriptor.of(kind, ("voronoi_dimensions",), bpy.types.EnumProperty)] = "3D"
    feature: Annotated[str, Descriptor.of(kind, ("feature",), bpy.types.EnumProperty)] = "F1"
    distance: Annotated[str, Descriptor.of(kind, ("distance",), bpy.types.EnumProperty)] = "EUCLIDEAN"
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


class Wave(StockNode, frozen=True, kw_only=True):
    """Wave Texture node: bands or rings of a periodic profile, distorted by fractal noise."""

    kind = bpy.types.ShaderNodeTexWave
    coordinates = ("Vector",)
    result = "Factor"
    wave_type: Annotated[str, Descriptor.of(kind, ("wave_type",), bpy.types.EnumProperty)] = "BANDS"
    bands_direction: Annotated[str, Descriptor.of(kind, ("bands_direction",), bpy.types.EnumProperty)] = "X"
    rings_direction: Annotated[str, Descriptor.of(kind, ("rings_direction",), bpy.types.EnumProperty)] = "X"
    wave_profile: Annotated[str, Descriptor.of(kind, ("wave_profile",), bpy.types.EnumProperty)] = "SIN"
    scale: Number = None
    distortion: Number = None
    detail: Number = None
    detail_scale: Number = None
    detail_roughness: Number = None
    phase_offset: Number = None


class Magic(StockNode, frozen=True, kw_only=True):
    """Magic Texture node: nested trigonometric turbulence."""

    kind = bpy.types.ShaderNodeTexMagic
    coordinates = ("Vector",)
    result = "Factor"
    turbulence_depth: int | None = None
    scale: Number = None
    distortion: Number = None


class Gabor(StockNode, frozen=True, kw_only=True):
    """Gabor Texture node: sparse oscillations sharing a frequency and an orientation, read as `Value`, `Phase` or `Intensity`."""

    kind = bpy.types.ShaderNodeTexGabor
    coordinates = ("Vector",)
    gabor_type: Annotated[str, Descriptor.of(kind, ("gabor_type",), bpy.types.EnumProperty)] = "2D"
    scale: Number = None
    frequency: Number = None
    anisotropy: Number = None
    orientation_2d: Number = None
    orientation_3d: Direction = None


class WhiteNoise(StockNode, frozen=True, kw_only=True):
    """White Noise Texture node: a uniform value and color hashed from the coordinates themselves."""

    kind = bpy.types.ShaderNodeTexWhiteNoise
    noise_dimensions: Annotated[str, Descriptor.of(kind, ("noise_dimensions",), bpy.types.EnumProperty)] = "3D"


# --- [SURROUNDINGS]


class AmbientOcclusion(StockNode, frozen=True, kw_only=True):
    """Ambient Occlusion node: openness to the sky within a distance, or thickness when it looks inside. Fully open while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeAmbientOcclusion
    coordinates = ()
    result = "AO"
    samples: int | None = None
    inside: bool = False
    only_local: bool = False
    color: Input[tuple[float, float, float, float]] | None = None
    distance: Number = None
    normal: Direction = None


class Bevel(StockNode, frozen=True, kw_only=True):
    """Bevel node: the normal of edges rounded to a radius. Unchanged while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeBevel
    coordinates = ()
    result = "Normal"
    samples: int | None = None
    radius: Number = None
    normal: Direction = None


class Raycast(StockNode, frozen=True, kw_only=True):
    """Raycast node from a position along a direction, read as `Is Hit`, `Self Hit`, `Hit Distance`, `Hit Position` or `Hit Normal`. No hit while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeRaycast
    coordinates = ("Position", "Direction")
    result = "Is Hit"
    only_local: bool = False
    length: Number = None

    def sampled(self, attributes: Mapping[str, type[bpy.types.NodeSocket]], *operands: Term) -> tuple[Expr, Mapping[str, Expr]]:
        """Casts the ray and returns it beside each named attribute of the surface it hits, zero without a hit and throughout EEVEE."""
        ports = tuple(starmap(SocketItem, attributes.items()))
        ray = self.node(*operands)
        names = wire_sockets(ZoneSection.SAMPLE, ((port, port.name) for port in ports))
        cast = msgspec.structs.replace(ray, inputs=(*ray.inputs, *names), content=Some(ZoneItems.of(ZoneSection.SAMPLE, ports)))
        return cast, project_sockets(cast, ZoneSection.SAMPLE, ports)


# --- [RANGES]


class MapRange(StockNode, frozen=True, kw_only=True):
    """Map Range node over floats, read at `Result`, the first enabled output."""

    kind = bpy.types.ShaderNodeMapRange
    coordinates = ("Value",)
    interpolation_type: Annotated[str, Descriptor.of(kind, ("interpolation_type",), bpy.types.EnumProperty)] = "LINEAR"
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def evolving(texture: Texture, point: Expr, time: Scalar, /, *, socket: str | int | None = None, socket_type: type[bpy.types.NodeSocket] | None = None) -> Expr:
    """Builds a texture node at a point evolving over time, along W where the texture reads one and along Z where it reads three axes."""
    match texture:
        case Noise(noise_dimensions="1D") | WhiteNoise(noise_dimensions="1D") | Voronoi(voronoi_dimensions="1D"):
            operands: tuple[Term, ...] = (None, point["X"])
        case Noise(noise_dimensions="4D") | WhiteNoise(noise_dimensions="4D") | Voronoi(voronoi_dimensions="4D"):
            operands = (point, time)
        case Noise(noise_dimensions="2D") | WhiteNoise(noise_dimensions="2D") | Voronoi(voronoi_dimensions="2D") | Gabor(gabor_type="2D"):
            operands = (point,)
        case _:
            operands = (point + xyz(z=time),)
    return texture.node(*operands, socket=socket, socket_type=socket_type)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AmbientOcclusion", "Bevel", "Gabor", "Magic", "MapRange", "Noise", "Raycast", "StockNode", "Texture", "Voronoi", "Wave", "WhiteNoise", "evolving"]
