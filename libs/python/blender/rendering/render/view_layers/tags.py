"""What a view layer is for, and the color that marks it in lists and on its nodes."""

import colorsys
from enum import auto, Enum
from itertools import batched, cycle, islice
from typing import Annotated, Final

import bpy
import mathutils

from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.rna.enums import enum_items

# --- [VALUES] ---------------------------------------------------------------------------

SATURATION: Final = 0.7
VALUE: Final = 0.36

# --- [TYPES] ----------------------------------------------------------------------------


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


class LayerTag(bpy.types.PropertyGroup):
    """Purpose and tag of a view layer."""

    role: Annotated[str, bpy.props.EnumProperty(name="Role", description="Beauty layers form image, data layers hold data passes and mattes", items=enum_items(Role))]
    color: Annotated[
        mathutils.Color,
        bpy.props.FloatVectorProperty(
            name="Tag", description="Layer color in lists and on its nodes", subtype="COLOR", min=0.0, max=1.0, default=mathutils.Color((VALUE,) * 3).from_srgb_to_scene_linear()[:]
        ),
    ]


# --- [OPERATIONS] -----------------------------------------------------------------------


def colors(count: int, palette: Palette = Palette.SPECTRUM, *, saturation: float = SATURATION, value: float = VALUE) -> tuple[tuple[float, float, float], ...]:
    """Returns scene-linear palette colors in list order, a published palette cycled and the spectrum spacing hues evenly on the color wheel."""
    encoded = (
        (colorsys.hsv_to_rgb(index / count, saturation, value) for index in range(count))
        if palette is Palette.SPECTRUM
        else (tuple(channel / 255 for channel in rgb) for rgb in islice(cycle(batched(bytes.fromhex(palette.value), 3, strict=True)), count))
    )
    return tuple((red, green, blue) for red, green, blue in (mathutils.Color(rgb).from_srgb_to_scene_linear()[:] for rgb in encoded))


# --- [COMPOSITION] ----------------------------------------------------------------------

LAYER_TAG: Final = Attachment(key="layer", form=LayerTag, owner=bpy.types.ViewLayer)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
