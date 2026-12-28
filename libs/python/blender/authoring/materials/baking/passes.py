"""What each pass of a bake samples, and how its image stores it."""

from collections.abc import Mapping
from typing import Literal, TYPE_CHECKING

import bpy
import msgspec

from rasm.nodes.expressions.values import Expr, Input

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Signal = bpy.types.NodeSocket | tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bpy.types.NodeSocket]


class Bake(msgspec.Struct, frozen=True, kw_only=True):
    """One image Cycles bakes.

    - `image`: Image to write into, or the width and height of a new one in 32-bit floats
    - `source`: A bake type of Cycles, an expression evaluated on every material, or a socket of each material, three of them packed as red, green and blue.
      Left out, the output of each material's shader group that has the name of the pass
    - `kind`: `NORMAL` where an expression or socket states a shading normal, which Cycles turns into `normal_space`
    - `normal_space`, `normal_swizzle`: Space of a normal, and the axis each channel stores
    - `samples`: Samples of an expression or socket. One is exact, except for nodes that draw at random such as Ambient Occlusion. A bake type takes the count of the scene
    - `displaced`: Keep the mesh as its materials displace it while an expression or socket is baked. Rays that measure the object itself need the shape before
    - `clear`: Empty every tile of the image first
    - `margin`, `margin_type`, `pass_filter`: Settings of the scene where unset. Tangent normals and UVs are always extended
    - `is_data`: Store a new image without a color space
    """

    image: bpy.types.Image | tuple[int, int]
    source: "rna_enums.BakePassTypeItems | Input[float | tuple[float, ...]] | Mapping[bpy.types.Material, Signal] | None" = None
    kind: Literal["EMIT", "NORMAL"] = "EMIT"
    normal_space: "rna_enums.NormalSpaceItems" = "TANGENT"
    normal_swizzle: "tuple[rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems]" = ("POS_X", "POS_Y", "POS_Z")
    samples: int = 1
    displaced: bool = True
    clear: bool = False
    margin: int | None = None
    margin_type: "rna_enums.BakeMarginTypeItems | None" = None
    pass_filter: "frozenset[rna_enums.BakePassFilterTypeItems] | None" = None
    is_data: bool = True

    @property
    def bake_type(self) -> "rna_enums.BakePassTypeItems":
        """What Cycles samples."""
        match self.source:
            case None | float() | int() | tuple() | Expr() | Mapping():
                return self.kind
            case native:
                return native


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bake"]
