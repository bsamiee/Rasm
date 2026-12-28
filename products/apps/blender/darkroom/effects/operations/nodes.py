"""Panel switches, menus over an enum, and nodes that hold an image or a color ramp."""

from collections.abc import Mapping
from enum import Enum
from typing import Annotated

import bpy
from expression import Some
import msgspec

from rasm.nodes.controls.images import Generated, Loaded
from rasm.nodes.controls.ramps import Ramp
from rasm.nodes.expressions.choices import menu
from rasm.nodes.expressions.terms import Expr, Input, Term
from rasm.nodes.interfaces.menus import MenuItem

# --- [TYPES] ----------------------------------------------------------------------------

type PanelToggle = Annotated[Input[bool], msgspec.Meta(description="Use the settings of this panel")]

# --- [OPERATIONS] -----------------------------------------------------------------------


def menu_switch[E: Enum](selector: Input[E], cases: Mapping[E, Term], /) -> Expr:
    """Selects a term by the enum member a menu holds, each member's own output telling whether it is chosen."""
    return menu(MenuItem.of(selector) if isinstance(selector, Enum) else selector, {MenuItem.of(member): term for member, term in cases.items()})


def image_node(content: Loaded | Generated, /) -> Expr:
    """Shows an image file or a generated image, the latter under its own key."""
    node = Expr(kind=bpy.types.CompositorNodeImage, content=Some(content), socket="Image", socket_type=bpy.types.NodeSocketColor)
    return node.keyed(content.ownership.key) if isinstance(content, Generated) else node


def color_ramp(ramp: Ramp, factor: Term, /) -> Expr:
    """Reads a ramp's color at a factor from 0 to 1."""
    return Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", factor),), content=Some(ramp), socket="Color", socket_type=bpy.types.NodeSocketColor)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PanelToggle", "color_ramp", "image_node", "menu_switch"]
