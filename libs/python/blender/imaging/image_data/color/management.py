"""Color management of a scene, node, output format or image editor, as a view rasters can form pixels through."""

from collections.abc import Mapping
from functools import partial
from typing import Annotated, Final, Literal

import bpy
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Name

# --- [VALUES] ---------------------------------------------------------------------------

NO_LOOK: Final[str] = "None"

# --- [TYPES] ----------------------------------------------------------------------------

type ColorspaceName = Annotated[Name, Descriptor(root=bpy.types.ColorManagedInputColorspaceSettings, prop=bpy.types.ColorManagedInputColorspaceSettings.bl_rna.properties["name"])]
type EmulationMode = Literal["OFF", "AUTO"]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


def working_space() -> WorkingSpace:
    """Returns the space of the open file's linear colors."""
    colorspace = bpy.data.colorspace
    return WorkingSpace(name=colorspace.working_space, interop_id=colorspace.working_space_interop_id or None)


def display_view(owner: bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay | bpy.types.ImageFormatSettings, /, *, adjusted: bool = True) -> DisplayView:
    """Reads how an owner turns linear colors into display colors.

    `adjusted=False` reads the display and view transform alone, leaving out the look, exposure, gamma, white balance and curves.

    Returns:
        The view, its curves sampled into a table.
    """
    settings, display = owner.view_settings, owner.display_settings.display_device
    if not adjusted:
        return DisplayView(display=display, view=settings.view_transform)
    curves = settings.curve_mapping if settings.use_curve_mapping else None
    black, white = (curves.black_level, curves.white_level) if curves is not None else (None, None)
    return DisplayView(
        display=display,
        view=settings.view_transform,
        looks_override=None if settings.look == NO_LOOK else settings.look,
        exposure=settings.exposure,
        gamma=settings.gamma,
        white_balance=WhitePoint.from_tint(settings.white_balance_temperature, settings.white_balance_tint) if settings.use_white_balance else None,
        curve_lut=sample_curves(curves) if curves is not None else None,
        curve_levels=((black.r, black.g, black.b), (white.r, white.g, white.b)) if black is not None and white is not None else None,
        curve_preserves_hue=curves is not None and curves.tone == "FILMLIKE",
    )


def image_editor_view(context: bpy.types.Context, image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[DisplayView]:
    """Reads how the context's Image Editor shows an image: through the scene's view, or by its display encoding alone."""

    def shown(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor) -> DisplayView:
        if image.use_view_as_render and image.source != "GENERATED" and space.display_channels not in {"ALPHA", "Z_BUFFER"}:
            return display_view(scene)
        display = scene.display_settings.display_device
        views, preferred = tuple(config.getViews(display)), config.getDefaultViewTransformName()
        default = preferred if preferred in views else config.getDefaultView(display)
        return DisplayView(display=display, view=next((view for view in views if view in {"Un-tone-mapped", "Standard"}), default), looks_override="")

    return combined(context_member(context, bpy.types.Scene), context_member(context, bpy.types.SpaceImageEditor)).map(shown)


def sample_curves(mapping: bpy.types.CurveMapping, /, *, samples: int = 1024, domain: tuple[float, float] = (0.0, 1.0)) -> NDArray[numpy.float32]:
    """Samples a curve mapping over a domain, as RGB rows, or as one column for the master curve of a film-like tone."""
    curves = tuple(mapping.curves)
    grid = numpy.linspace(*domain, samples).tolist()
    master = partial(mapping.evaluate, curves[3]) if len(curves) > 3 else float
    table = (
        numpy.fromiter(map(master, grid), dtype=numpy.float32, count=samples)
        if mapping.tone == "FILMLIKE"
        else numpy.stack(
            tuple(numpy.fromiter((master(mapping.evaluate(curve, value)) for value in grid), dtype=numpy.float32, count=samples) for curve in (curves[:3] if len(curves) >= 3 else curves[:1] * 3)),
            axis=-1,
        )
    )
    table.setflags(write=False)
    return table


# --- [WRITING]


def display_view_properties(view: DisplayView, /, *, emulation: EmulationMode = "AUTO", exposure: bool = True) -> Mapping[RnaPath, Value]:
    """Returns the properties that give a scene, node or output format a view, for `assigned`.

    `exposure=False` leaves out exposure and gamma, for a graph that applies them itself. Curves are switched off or on and keep their points.
    """
    white = view.white_balance
    settings: dict[str, Value] = {
        "view_transform": view.view,
        "look": view.looks_override or NO_LOOK,
        **({"exposure": view.exposure, "gamma": view.gamma} if exposure else {}),
        "use_curve_mapping": view.curve_lut is not None,
        "use_white_balance": white is not None,
        **({"white_balance_temperature": white.temperature, "white_balance_tint": white.tint} if white is not None else {}),
    }
    return {("display_settings", "display_device"): view.display, ("display_settings", "emulation"): emulation, **{("view_settings", name): value for name, value in settings.items()}}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NO_LOOK", "ColorspaceName", "EmulationMode", "display_view", "display_view_properties", "image_editor_view", "sample_curves", "working_space"]
