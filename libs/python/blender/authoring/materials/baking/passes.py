"""Bake passes, shader signals and projection settings."""

from collections.abc import Callable, Mapping
from typing import NotRequired, TYPE_CHECKING, TypedDict

import bpy
import msgspec

from rasm.nodes.expressions.values import Input

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Signal = bpy.types.NodeSocket | Channel | tuple[Channel, Channel, Channel]
type Source = rna_enums.BakePassTypeItems | ShaderField | Normals | Closures | Displacement | Mapping[bpy.types.Material, Signal]


class Channel(msgspec.Struct, frozen=True, kw_only=True):
    """Live scalar encoded as socket times scale plus offset."""

    socket: bpy.types.NodeSocket
    scale: float = 1.0
    offset: float = 0.0


class Normals(msgspec.Struct, frozen=True, kw_only=True):
    """Live shader normals. Omit sockets to select the named group output."""

    sockets: Mapping[bpy.types.Material, bpy.types.NodeSocket] | None = None


class ShaderField(msgspec.Struct, frozen=True, kw_only=True):
    """A shader term evaluated on all sampled material slots."""

    value: Input


class Closures(msgspec.Struct, frozen=True, kw_only=True):
    """Three values of every closure of the sampled materials, each closure giving its own from the inputs it is wired to.

    The shaders that mix and add closures weigh the values as they weigh the closures. An input holds
    its number, or an expression where something is linked to it, and `None` where it has neither.
    """

    lanes: Callable[[bpy.types.Node, Mapping[str, Input]], tuple[Input[float], Input[float], Input[float]]]


class Displacement(msgspec.Struct, frozen=True, kw_only=True):
    """The offset each sampled material asks of the mesh, in scene units along the axes of the world, 0 without one."""


class Projection(msgspec.Struct, frozen=True, kw_only=True):
    """Project selected donors onto the receiver through native Cycles rays.

    An object cage shares the receiver's face and corner order. A numeric cage
    offsets the receiver by that distance. Zero ray distance leaves rays unbounded.
    """

    sources: tuple[bpy.types.Object, ...]
    cage: bpy.types.Object | float | None = None
    max_ray_distance: float = 0.0


class Bake(msgspec.Struct, frozen=True, kw_only=True):
    """One Cycles pass or unlit field, stored in an image or new float32 buffer.

    Use width and height to allocate an image. `is_data` sets the new image's
    color interpretation. A three-channel binding packs RGB. An omitted source
    uses the map key to select an output from each supplied live shader group.
    Deterministic fields sample once to avoid accumulating identical float32
    values. Increase `field_samples` for stochastic nodes such as occlusion.
    Native passes retain the scene's sample count.
    `displaced` keeps the mesh as the materials displace it while a field is
    baked. Turn it off for the shape before displacement, as rays that measure
    the object need. An unset margin or pass filter inherits the scene setting.
    Clearing affects every tile. Cycles uses Extend margins for tangent normals and UV passes.
    """

    image: bpy.types.Image | tuple[int, int]
    source: Source | None = None
    normal_space: "rna_enums.NormalSpaceItems" = "TANGENT"
    normal_swizzle: "tuple[rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems]" = ("POS_X", "POS_Y", "POS_Z")
    clear: bool = False
    margin: int | None = None
    margin_type: "rna_enums.BakeMarginTypeItems | None" = None
    pass_filter: "frozenset[rna_enums.BakePassFilterTypeItems] | None" = None
    is_data: bool = True
    field_samples: int = 1
    displaced: bool = True

    @property
    def kind(self) -> "rna_enums.BakePassTypeItems":
        """Native sampling pass."""
        match self.source:
            case Normals():
                return "NORMAL"
            case None | ShaderField() | Closures() | Displacement() | Mapping():
                return "EMIT"
            case native:
                return native


class BakeOptions(TypedDict):
    """UV selection, projection, shader groups and image tiles shared by a bake."""

    uv_map: str
    projection: NotRequired[Projection | None]
    namespace: NotRequired[str]
    groups: NotRequired[Mapping[bpy.types.Material, bpy.types.ShaderNodeGroup]]
    tiles: NotRequired[tuple[int, ...]]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bake", "BakeOptions", "Channel", "Closures", "Displacement", "Normals", "Projection", "ShaderField", "Signal", "Source"]
