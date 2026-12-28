"""Mix a result back over the picture it started from, by a blend mode, an opacity and masks."""

from collections.abc import Callable, Iterable
from enum import Enum
import functools
from itertools import count
from typing import Annotated, Final, Protocol, Self, TYPE_CHECKING

import bpy
import msgspec
import psdtags
import PyOpenColorIO

from rasm.compositing.color.transforms import laid_over, straight
from rasm.compositing.operations.masks import Mask, MaskSource
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.values import Expr, Input, math, mix, set_alpha
from rasm.nodes.groups.definitions import group_input, node_group, NodeGroup
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.items import MenuItems
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Fixed, Socket
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier, Unit
from rasm.render.compositor_effects import COLOR_INPUT

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

FORMULAS: Final = Descriptor.of(bpy.types.ShaderNodeMix, "blend_type", bpy.types.EnumProperty).prop
MIX: Final = FORMULAS.enum_items["MIX"].name
MODE: Final = Socket(key="mode", name="Blend", kind=bpy.types.NodeSocketMenu, description="Mix node formula mixing result with base", default_value=MIX, items=MenuItems.of(FORMULAS).items)
OPACITY: Final = Socket(key="opacity", kind=bpy.types.NodeSocketFloatFactor, description="Share of result mixed over base", default_value=1.0)
MIX_BASE: Final = Socket(key="base", kind=bpy.types.NodeSocketColor)
MIX_RESULT: Final = Socket(key="result", kind=bpy.types.NodeSocketColor)
MIX_WEIGHT: Final = msgspec.structs.replace(OPACITY, key="weight")

# --- [TYPES] ----------------------------------------------------------------------------


class Keyed(Protocol):
    """Record that states its key, empty until it joins others."""

    @property
    def key(self) -> Identifier:
        """Name of the record among its neighbors."""

    def __replace__(self, *, key: Identifier) -> Self:
        """Returns the same record under another key."""


class MaskOperation(Enum):
    """Join of a mask with the masks before it, valued by the Math node operation."""

    _value_: "rna_enums.NodeMathItems"
    ADD = "MAXIMUM"
    SUBTRACT = "SUBTRACT"
    MULTIPLY = "MULTIPLY"


class BlendMask(Mask, frozen=True, kw_only=True):
    """Part of the picture a result shows in."""

    source: Annotated[Input[MaskSource], msgspec.Meta(description="Where the mask comes from")] = MaskSource.SHAPE
    operation: Annotated[Input[MaskOperation], msgspec.Meta(description="Join with the masks before it")] = MaskOperation.ADD
    key: Annotated[str, Fixed] = ""


class Blend(msgspec.Struct, frozen=True, kw_only=True):
    """Mix of a result over the picture it started from, its mode one of the names the Mix node lists."""

    mode: Input[str] = MIX
    opacity: Input[Unit] = 1.0
    masks: tuple[BlendMask, ...] = ()

    def __post_init__(self) -> None:
        """Gives each new mask a key of its own."""
        msgspec.structs.force_setattr(self, "masks", keyed(self.masks, lambda _: item_key(Mask)))

    @property
    def sockets(self) -> tuple[Socket, ...]:
        """Menu of the blend modes this Blender offers, and the opacity."""
        return msgspec.structs.replace(MODE, default_value=self.mode), msgspec.structs.replace(OPACITY, default_value=self.opacity)

    def coverage(self, image: Expr, aspect: Input[float], scale: Input[float], config: PyOpenColorIO.Config, /) -> Outcome[Expr | None]:
        """Joins the masks in order over the displayed frame of an image, inside a graph.

        Returns:
            Coverage from 0 to 1, or nothing where the blend has no mask.
        """

        def over_all(covers: tuple[Expr, ...]) -> Expr:
            first, *rest = zip(self.masks, covers, strict=True)
            return functools.reduce(lambda held, pair: joined(held, pair[1], pair[0].operation), rest, started(first[1], first[0].operation))

        covers = accumulated(mask.coverage(image, aspect, scale, config) for mask in self.masks)
        return covers.map(lambda found: over_all(found) if found else None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def keyed[T: Keyed](items: Iterable[T], stem: Callable[[T], Identifier], /, *, taken: frozenset[Identifier] = frozenset()) -> tuple[T, ...]:
    """Gives each item without a key the first free one, as `mask_2`.

    Returns:
        The items in order, the others under the keys they had.

    Raises:
        ValueError: Two items state one key, or an item states one of `taken`.
    """
    held = tuple(items)
    stated = tuple(item.key for item in held if item.key)
    used = {*taken, *stated}
    if len(used) < len(taken) + len(stated):
        raise ValueError(f"Two items share a key: {', '.join(stated)}")

    def fresh(name: Identifier) -> Identifier:
        key = next(key for number in count(1) if (key := f"{name}_{number}") not in used)
        used.add(key)
        return key

    return tuple(item if item.key else item.__replace__(key=fresh(stem(item))) for item in held)


def started(cover: Expr, operation: Input[MaskOperation], /) -> Expr:
    """Coverage the first mask leaves, one that takes away starting from the whole picture."""
    return menu_switch(operation, {MaskOperation.ADD: cover, MaskOperation.SUBTRACT: math("SUBTRACT", 1.0, cover), MaskOperation.MULTIPLY: cover})


@node_group(bpy.types.CompositorNodeTree, key="masks_joined")
def joined(coverage: Expr, cover: Expr, operation: Input[MaskOperation] = MaskOperation.ADD) -> Expr:
    """Joins a mask to the coverage of the masks before it."""
    return menu_switch(operation, {held: math(held.value, coverage, cover, clamp=True) for held in MaskOperation})


def photoshop(name: str, /) -> psdtags.PsdBlendMode:
    """Photoshop mode of a blend mode by the name the Mix node gives it."""
    match next(item.identifier for item in FORMULAS.enum_items if item.name == name):
        case "MIX":
            return psdtags.PsdBlendMode.NORMAL
        case "ADD":
            return psdtags.PsdBlendMode.LINEAR_DODGE
        case "BURN":
            return psdtags.PsdBlendMode.COLOR_BURN
        case "DODGE":
            return psdtags.PsdBlendMode.COLOR_DODGE
        case "VALUE":
            return psdtags.PsdBlendMode.LUMINOSITY
        case identifier:
            return psdtags.PsdBlendMode[identifier]


def mixed_back(key: Identifier, base: Input, result: Input, mode: Input, weight: Input, /, *, over: bool = False) -> Outcome[Expr]:
    """Places the shared group that blends a result with its base under the stored key `<key>_mixback`.

    Returns:
        The result in place of its base by the weight. One that is a picture of its own lies `over` the base, which shows around and through it.
    """
    return mixback(over=over).map(lambda group: group.node({MIX_BASE.key: base, MIX_RESULT.key: result, MODE.key: mode, MIX_WEIGHT.key: weight}, COLOR_INPUT.key).keyed(f"{key}_mixback"))


@functools.cache
def mixback(*, over: bool) -> Outcome[NodeGroup]:
    """Returns the shared group that blends straight colors by a formula where a result and its base both cover, without clamping light."""
    base, result, weight = map(group_input, (MIX_BASE, MIX_RESULT, MIX_WEIGHT))
    background, foreground = straight(base), straight(result)
    pure = menu_switch(
        group_input(MODE),
        {item: mix(1.0, background, foreground, blend=formula.identifier, socket_type=bpy.types.NodeSocketColor) for formula, item in zip(FORMULAS.enum_items, MODE.items, strict=True)},
    )
    shared = base["Alpha"] if over else math("DIVIDE", base["Alpha"], result["Alpha"], clamp=True)
    blended = switch(pure.at(MIX), mix(shared, result, set_alpha(set_alpha(pure, 1.0), result["Alpha"], mask=True)), result)
    key, name, shown = ("mixback_over", "Lay Over", laid_over(base, blended, weight)) if over else ("mixback", "Mix Back", mix(weight, base, blended))
    interface = Interface(inputs=(MIX_BASE, MIX_RESULT, MODE, MIX_WEIGHT), outputs=(COLOR_INPUT,))
    return NodeGroup.of(key, interface, {COLOR_INPUT.key: shown}, bpy.types.CompositorNodeTree, name=name)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Blend", "BlendMask", "MaskOperation"]
