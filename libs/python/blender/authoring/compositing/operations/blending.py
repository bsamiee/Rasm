"""Blend compositor results over a base image using the selected mode, opacity and mask coverage."""

import functools
from typing import Annotated, Final

import bpy
from expression import Some
import msgspec
import psdtags
import PyOpenColorIO

from rasm.compositing.color.transforms import straight, with_alpha
from rasm.compositing.effects.entries import COLOR_INPUT
from rasm.compositing.operations.masks import input_socket, mask_coverage, masked
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions.choices import menu, switched
from rasm.nodes.expressions.placement import group_input, place_group
from rasm.nodes.expressions.terms import Expr, mixed, Term
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

BLEND: Final[Identifier] = "blend"
MASKS_KEY: Final[Identifier] = "masks"
FORMULAS: Final = Descriptor.of(bpy.types.ShaderNodeMix, ("blend_type",), bpy.types.EnumProperty).prop
MODE: Final = Socket(
    key="mode", name="Blend", kind=bpy.types.NodeSocketMenu, description="Mix node formula mixing result with base", default_value=FORMULAS.enum_items["MIX"].name, items=MenuItems.of(FORMULAS).items
)
OPACITY: Final = Socket(key="opacity", kind=bpy.types.NodeSocketFloatFactor, description="Share of result mixed over base", default_value=1.0)
MIX_BASE: Final = Socket(key="base", kind=bpy.types.NodeSocketColor)
MIX_RESULT: Final = Socket(key="result", kind=bpy.types.NodeSocketColor)
MIX_WEIGHT: Final = msgspec.structs.replace(OPACITY, key="weight")

# --- [TYPES] ----------------------------------------------------------------------------


class Blend(msgspec.Struct, frozen=True, kw_only=True):
    """Count of the masks limiting where a result mixes over its base, mode and opacity held by the blend sockets."""

    masks: Annotated[int, msgspec.Meta(ge=0)] = 0

    @property
    def interface(self) -> Interface:
        """Mode and opacity sockets, then one panel per mask under `masks`."""
        return Interface(inputs=(MODE, OPACITY), panels=(InterfacePanel.of(MASKS_KEY, Interface(panels=masked(self.masks))),) if self.masks else ())

    @property
    def panel(self) -> InterfacePanel:
        """Blend panel of an entry group, its items keyed under `BLEND`."""
        return InterfacePanel.of(BLEND, self.interface)


# --- [OPERATIONS] -----------------------------------------------------------------------


def photoshop(name: str) -> psdtags.PsdBlendMode:
    """Photoshop mode of a Mix formula's menu item."""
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


def mixed_back(key: Identifier, base: Term, result: Term, mode: Term, mask_weight: Term) -> Outcome[Expr]:
    """Places the shared mix-back group under the stored key `<key>_mixback`."""
    return mixback().map(lambda group: place_group(group, {MIX_BASE.key: base, MIX_RESULT.key: result, MODE.key: mode, MIX_WEIGHT.key: mask_weight}, COLOR_INPUT.key).keyed(f"{key}_mixback"))


@functools.cache
def mixback() -> Outcome[NodeGroup]:
    """Returns the shared HDR blend group mixing straight colors per formula over base by coverage."""
    base, result = input_socket(MIX_BASE), input_socket(MIX_RESULT)
    background, foreground = straight(base), straight(result)
    pure = menu(
        input_socket(MODE),
        {item: mixed(1.0, background, foreground, blend=formula.identifier, socket_type=bpy.types.NodeSocketColor) for formula, item in zip(FORMULAS.enum_items, MODE.items, strict=True)},
    )
    covered = with_alpha(with_alpha(mixed(base["Alpha"], foreground, pure), 1.0), result["Alpha"], masked=True)
    mixed_result = switched(pure.at(FORMULAS.enum_items["MIX"].name), covered, result)
    interface = Interface(inputs=(MIX_BASE, MIX_RESULT, MODE, MIX_WEIGHT), outputs=(COLOR_INPUT,))
    return build_group("mixback", interface, {COLOR_INPUT.key: mixed(input_socket(MIX_WEIGHT), base, mixed_result)}, bpy.types.CompositorNodeTree, name=Some("Mix Back"))


def blended(blend: Blend, base: Term, result: Expr, frame: tuple[Expr, Term, Term], config: PyOpenColorIO.Config) -> Outcome[Expr]:
    """Mixes a result back over its base through the blend panel's mode and opacity, weighted by its masks."""
    weight = group_input(item_key(BLEND, OPACITY.key))
    return (
        mask_coverage(blend.masks, *frame, lambda key: group_input(item_key(BLEND, MASKS_KEY, key)), config)
        .map(lambda held_mask: held_mask.map(lambda held: weight * held).default_value(weight))
        .bind(lambda weighted: mixed_back(BLEND, base, result, group_input(item_key(BLEND, MODE.key)), weighted))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BLEND", "OPACITY", "Blend", "blended", "mixed_back", "photoshop"]
