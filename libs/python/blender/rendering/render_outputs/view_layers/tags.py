"""View layer roles, palette tags, order and material overrides."""

import colorsys
from enum import auto, Enum
from functools import partial
from typing import Annotated, Final

import bpy
from expression.extra.result import catch
import mathutils
import numpy

from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.enums import enum_choices
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.rna.writes import written
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ---------------------------------------------------------------------------


class Role(Enum):
    """View layer purpose."""

    BEAUTY = auto()
    DATA = auto()


class Palette(Enum):
    """Evenly spaced hues or published color palettes in sRGB."""

    SPECTRUM = ""
    DESIGN_LIBRARY = "648FFF 785EF0 DC267F FE6100 FFB000"
    WONG = "000000 E69F00 56B4E9 009E73 F0E442 0072B2 D55E00 CC79A7"
    TOL = "332288 117733 44AA99 88CCEE DDCC77 CC6677 AA4499 882255"


# --- [CONSTANTS] -----------------------------------------------------------------------

SATURATION: Final = 0.7
VALUE: Final = 0.36

# --- [MODELS] ---------------------------------------------------------------------------


class LayerTag(bpy.types.PropertyGroup):
    """Purpose and tag of a view layer."""

    role: Annotated[str, bpy.props.EnumProperty(name="Role", description="Beauty layers form image, data layers hold data passes and mattes", items=enum_choices(Role))]
    color: Annotated[
        mathutils.Color,
        bpy.props.FloatVectorProperty(
            name="Tag", description="Layer color in lists and on its nodes", subtype="COLOR", min=0.0, max=1.0, default=mathutils.Color((VALUE,) * 3).from_srgb_to_scene_linear()[:]
        ),
    ]


# --- [OPERATIONS] ----------------------------------------------------------------------


def moved_layer(context: bpy.types.Context, current: int, row: int) -> Outcome[None]:
    """Moves the context scene's view layer at `current` to `row`."""
    return rooted(bpy.types.Scene, context).bind(
        lambda scene: catch(scene.view_layers.move, exception=RuntimeError)(current, row).map(lambda _: None).map_error(partial(Fault.of, HostReason.REFUSED, scene.view_layers))
    )


def colors(count: int, palette: Palette = Palette.SPECTRUM, *, saturation: float = SATURATION, value: float = VALUE) -> tuple[tuple[float, float, float], ...]:
    """Returns scene-linear palette colors in list order, a published palette cycled and the spectrum spacing hues evenly on the color wheel."""
    encoded = (
        tuple(colorsys.hsv_to_rgb(index / count, saturation, value) for index in range(count))
        if palette is Palette.SPECTRUM
        else tuple(map(tuple, numpy.resize(numpy.frombuffer(bytes.fromhex(palette.value), numpy.uint8).reshape(-1, 3), (count, 3)) / 255))
    )
    return tuple((red, green, blue) for red, green, blue in (mathutils.Color(rgb).from_srgb_to_scene_linear()[:] for rgb in encoded))


def toggled_override(layer: bpy.types.ViewLayer, material: bpy.types.Material, /) -> Outcome[bool]:
    """Toggles the selected material override and returns whether it is active."""
    requested = material if layer.material_override != material else None
    return written(layer, ("material_override",), requested).map(lambda _: requested is not None)


# --- [COMPOSITION] ---------------------------------------------------------------------

LAYER_TAG: Final = Attachment(key="layer", form=LayerTag, owner=bpy.types.ViewLayer)


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["LAYER_TAG", "SATURATION", "VALUE", "LayerTag", "Palette", "Role", "colors", "moved_layer", "toggled_override"]
