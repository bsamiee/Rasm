"""Nodes stated as records of native settings and inputs, each input a number or an expression."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions.terms import Expr, Input, Scalar, Term, xyz
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.stock import resolve_stocks, StockInput
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

OUTPUTS: Final[Mapping[str | int, type[bpy.types.NodeSocket]]] = MappingProxyType({
    "Color": bpy.types.NodeSocketColor,
    **dict.fromkeys(("Hit Normal", "Hit Position", "Normal", "Position"), bpy.types.NodeSocketVector),
})

# --- [TYPES] ----------------------------------------------------------------------------

type Texture = Noise | Voronoi | Wave | Magic | Gabor | WhiteNoise
type Number = Input[float] | None
type Direction = Input[tuple[float, float, float]] | None


class NodeSettings(msgspec.Struct, frozen=True, kw_only=True):
    """One stock node's stated values: fields its RNA declares are its members holding host identifiers, every other field the input its display name names, left at the node's own value while None."""

    kind: ClassVar[type[bpy.types.Node]]
    coordinates: ClassVar[tuple[str, ...]] = ("Vector", "W")
    result: ClassVar[str | int] = 0

    @classmethod
    def options(cls, member: str, /) -> tuple[str, ...]:
        """Valid identifiers of an enumeration the node declares."""
        prop = cls.kind.bl_rna.properties.get(member)
        return tuple(item.identifier for item in prop.enum_items) if isinstance(prop, bpy.types.EnumProperty) else ()

    @property
    def sockets(self) -> tuple[Socket, ...]:
        """Group sockets of every input field by field name, each declared as the stock node declares its input."""
        rna = self.kind.bl_rna.properties
        return tuple(
            Socket(key=field, kind=StockInput(node=self.kind, input=bpy.path.display_name(field)), default_value=None if isinstance(value, msgspec.Struct) else value)
            for field, value in msgspec.structs.asdict(self).items()
            if field not in rna
        )

    def settled(self) -> Outcome[Self]:
        """Returns the record with every input left to the node at the value Blender gives it."""
        silent = {socket.key: kind for socket in self.sockets if getattr(self, socket.key) is None and isinstance(kind := socket.kind, StockInput)}
        return resolve_stocks(silent.values()).map(lambda specs: msgspec.structs.replace(self, **{field: specs[stock].default_value for field, stock in silent.items()}))

    def node(self, *operands: Term, socket: str | int | None = None, socket_type: type[bpy.types.NodeSocket] | None = None) -> Expr:
        """Builds the node over its coordinates and stated fields, the reconciler leaving sockets the members disable unlinked."""
        rna = self.kind.bl_rna.properties
        stated = {field: value for field, value in msgspec.structs.asdict(self).items() if value is not None}
        read = self.result if socket is None else socket
        return Expr(
            kind=self.kind,
            inputs=(*zip(self.coordinates, operands), *((bpy.path.display_name(field), value) for field, value in stated.items() if field not in rna)),
            members={field: value for field, value in stated.items() if field in rna},
            socket=read,
            socket_type=socket_type or OUTPUTS.get(read, bpy.types.NodeSocketFloat),
        )


# --- [TEXTURES]


class Noise(NodeSettings, frozen=True, kw_only=True):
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


class Voronoi(NodeSettings, frozen=True, kw_only=True):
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


class Wave(NodeSettings, frozen=True, kw_only=True):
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


class Magic(NodeSettings, frozen=True, kw_only=True):
    """Magic Texture node: nested trigonometric turbulence."""

    kind = bpy.types.ShaderNodeTexMagic
    coordinates = ("Vector",)
    result = "Factor"
    turbulence_depth: int | None = None
    scale: Number = None
    distortion: Number = None


class Gabor(NodeSettings, frozen=True, kw_only=True):
    """Gabor Texture node: sparse oscillations sharing a frequency and an orientation, read as `Value`, `Phase` or `Intensity`."""

    kind = bpy.types.ShaderNodeTexGabor
    coordinates = ("Vector",)
    gabor_type: Annotated[str, Descriptor.of(kind, ("gabor_type",), bpy.types.EnumProperty)] = "2D"
    scale: Number = None
    frequency: Number = None
    anisotropy: Number = None
    orientation_2d: Number = None
    orientation_3d: Direction = None


class WhiteNoise(NodeSettings, frozen=True, kw_only=True):
    """White Noise Texture node: a uniform value and color hashed from the coordinates themselves."""

    kind = bpy.types.ShaderNodeTexWhiteNoise
    noise_dimensions: Annotated[str, Descriptor.of(kind, ("noise_dimensions",), bpy.types.EnumProperty)] = "3D"


# --- [SURROUNDINGS]


class AmbientOcclusion(NodeSettings, frozen=True, kw_only=True):
    """Ambient Occlusion node: openness to the sky within a distance, or thickness when it looks inside. Fully open while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeAmbientOcclusion
    coordinates = ()
    result = "AO"
    samples: int | None = None
    inside: bool = False
    only_local: bool = False
    distance: Number = None
    normal: Direction = None


class Bevel(NodeSettings, frozen=True, kw_only=True):
    """Bevel node: the normal of edges rounded to a radius. Unchanged while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeBevel
    coordinates = ()
    result = "Normal"
    samples: int | None = None
    radius: Number = None
    normal: Direction = None


class Raycast(NodeSettings, frozen=True, kw_only=True):
    """Raycast node from a position along a direction, read as `Is Hit`, `Self Hit`, `Hit Distance`, `Hit Position` or `Hit Normal`. No hit while Cycles displaces the mesh."""

    kind = bpy.types.ShaderNodeRaycast
    coordinates = ("Position", "Direction")
    result = "Is Hit"
    only_local: bool = False
    length: Number = None


# --- [RANGES]


class MapRange(NodeSettings, frozen=True, kw_only=True):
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

    @numpy.errstate(over="raise", invalid="raise", under="ignore")
    def bounds(self) -> Outcome[tuple[float, float]]:
        """Encloses finite CPU Geometry Nodes outputs of record settings under separate round-to-nearest binary32 arithmetic."""
        limits = numpy.finfo(numpy.float32)

        def rounded(values: ArrayLike) -> NDArray[numpy.float32]:
            native_vals = numpy.asarray(values, dtype=numpy.float32)
            ends = numpy.asarray((native_vals.min(), native_vals.max()), dtype=numpy.float32)
            return numpy.where(numpy.abs(ends) <= limits.tiny, numpy.asarray((-limits.tiny, limits.tiny), dtype=numpy.float32), ends)

        def bounded(targets: NDArray[numpy.float32]) -> Outcome[tuple[float, float]]:
            a, b = (rounded(value) for value in targets)
            match self.interpolation_type:
                case "LINEAR" | "STEPPED" if self.clamp:
                    span = rounded(numpy.concatenate((a, b)))
                case "SMOOTHSTEP" | "SMOOTHERSTEP" as mode:
                    factor = 1.0 + (2.0 if mode == "SMOOTHSTEP" else 12.0) * limits.eps
                    delta = rounded(b[:, None] - a)
                    product = rounded(delta[:, None] * numpy.asarray((0.0, factor), dtype=numpy.float32))
                    span = rounded(a[:, None] + product)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, type(self), self, member="finite output bounds"))
            low, high = span
            return Ok((float(low), float(high)))

        def enclosed(held: Self) -> Outcome[tuple[float, float]]:
            targets = numpy.asarray((held.to_min, held.to_max), dtype=numpy.float32)
            return bounded(targets) if numpy.isfinite(targets).all() else Error(Fault.of(Reason.OUTSIDE, type(self), self, member="finite binary32 targets"))

        try:
            return self.settled().bind(enclosed)
        except FloatingPointError as error:
            return Error(Fault.of(Reason.FAILED, self, error))


# --- [OPERATIONS] -----------------------------------------------------------------------


def dimensions(texture: Texture, /) -> int:
    """Coordinate axes a texture reads by its dimensions member, Wave and Magic reading three."""
    match texture:
        case Noise(noise_dimensions=held) | WhiteNoise(noise_dimensions=held) | Voronoi(voronoi_dimensions=held) | Gabor(gabor_type=held):
            return int(held.removesuffix("D"))
        case _:
            return 3


def evolving(texture: Texture, point: Expr, time: Scalar, /, *, socket: str | int | None = None, socket_type: type[bpy.types.NodeSocket] | None = None) -> Expr:
    """Builds a texture node at a point evolving over time by its dimensions."""
    coordinates: Mapping[int, tuple[Term, ...]] = {1: (point, point["X"]), 3: (point + xyz(z=time), time)}
    return texture.node(*coordinates.get(dimensions(texture), (point, time)), socket=socket, socket_type=socket_type)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AmbientOcclusion", "Bevel", "Gabor", "Magic", "MapRange", "NodeSettings", "Noise", "Raycast", "Texture", "Voronoi", "Wave", "WhiteNoise", "dimensions", "evolving"]
