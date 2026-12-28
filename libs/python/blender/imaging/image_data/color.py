"""Color management of a scene: its display, view and working space, and the OpenColorIO configuration a person installed."""

from collections.abc import Callable, Mapping
from functools import partial
from itertools import chain
import os
from pathlib import Path
from typing import Annotated, Final, Literal

import bpy
from expression import Error, Ok, option
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.rasters.color.authoring import ConfigBuild
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.processors import called, color_space, WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Name
from rasm.records.files import atomic_write, copy_files, make_folder, remove_folder

# --- [VALUES] ---------------------------------------------------------------------------

NO_LOOK: Final[str] = "None"

_FILE: Final = PyOpenColorIO.OCIO_CONFIG_DEFAULT_NAME + PyOpenColorIO.OCIO_CONFIG_DEFAULT_FILE_EXT
_FOLDER: Final = "colormanagement"

# --- [TYPES] ----------------------------------------------------------------------------

type ColorspaceName = Annotated[Name, Descriptor(root=bpy.types.ColorManagedInputColorspaceSettings, prop=bpy.types.ColorManagedInputColorspaceSettings.bl_rna.properties["name"])]
type EmulationMode = Literal["OFF", "AUTO"]


class ConfigView(msgspec.Struct, frozen=True, kw_only=True):
    """View transform to add: an operation on colors of `space`, giving colors of `display_space`."""

    name: str
    description: str
    transform: Callable[[], Outcome[PyOpenColorIO.Transform]]
    space: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
    display_space: str = PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY

    def built(self, config: PyOpenColorIO.Config, /) -> Outcome[PyOpenColorIO.ViewTransform]:
        """Returns the scene-referred view transform for a configuration."""

        def viewing(transform: PyOpenColorIO.Transform, space: str) -> PyOpenColorIO.ViewTransform:
            return PyOpenColorIO.ViewTransform(
                referenceSpace=PyOpenColorIO.REFERENCE_SPACE_SCENE,
                name=self.name,
                description=self.description,
                fromReference=PyOpenColorIO.GroupTransform([
                    PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_INTERCHANGE_SCENE, dst=space),
                    transform,
                    PyOpenColorIO.ColorSpaceTransform(src=space, dst=self.display_space),
                ]),
            )

        return combined(self.transform(), color_space(config, self.space).map(PyOpenColorIO.ColorSpace.getName)).map(viewing)


class UserConfig(msgspec.Struct, frozen=True, kw_only=True):
    """Color configuration in the user's Blender folder, which Blender reads on its next start in place of its own.

    It is Blender's with `build` and `views` added. `destination` is another folder to write, for a `BLENDER_OCIO` variable to name.
    """

    build: ConfigBuild = msgspec.field(default_factory=ConfigBuild)
    views: tuple[ConfigView, ...] = ()
    destination: Path | None = None

    @property
    def folder(self) -> Path:
        """Folder of the configuration."""
        return self.destination or Path(bpy.utils.user_resource("DATAFILES", path=_FOLDER))

    def install(self, namespace: str, /) -> Outcome[Path]:
        """Writes the configuration, keeping views an earlier install added and, under the namespace, the folder the first one replaced.

        Returns:
            Ok(configuration file), or the faults of the views, the merge or the write, the folder left as it was.
        """
        folder, kept = self.folder, self.folder / namespace

        def staged(stage: Path) -> Outcome[object]:
            prior = kept if kept.is_dir() else folder
            return (
                self
                ._merged()
                .bind(lambda parts: parts[1].staged(parts[0], stage))
                .bind(lambda config: atomic_write(stage / _FILE, config.serialize().encode()))
                .bind(lambda _: copy_files(((prior, stage / namespace),)) if prior.is_dir() else make_folder(stage / namespace))
            )

        return atomic_write(folder, staged).map(lambda written: written / _FILE)

    def restore(self, namespace: str, /) -> Outcome[Path]:
        """Puts back the folder the namespace's first install replaced, or removes the folder where there was none."""
        folder, kept = self.folder, self.folder / namespace
        if not kept.is_dir():
            return Error(Fault.of(Reason.ABSENT, folder, member=f"configuration kept for {namespace}"))
        return atomic_write(folder, lambda stage: copy_files(((kept, stage),))) if any(kept.iterdir()) else remove_folder(folder)

    def _merged(self) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
        earlier = self.folder / _FILE

        def read(path: Path) -> Outcome[PyOpenColorIO.Config]:
            return called(PyOpenColorIO.Config.CreateFromFile, path, str(path))

        def merged(config: PyOpenColorIO.Config, prior: PyOpenColorIO.Config | None) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
            rows = accumulated(view.built(config) for view in self.views)
            build = rows.map(lambda held: msgspec.structs.replace(self.build, view_transforms=(*self.build.view_transforms, *held)))
            return build.bind(lambda held: held.keeping(config, prior) if prior is not None else Ok(held)).map(lambda held: (config, held))

        return combined(bundled_config().bind(read), read(earlier) if earlier.is_file() else Ok(None)).bind(merged)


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


def display_view_properties(view: DisplayView, /, *, emulation: EmulationMode = "AUTO", exposure: bool = True) -> Mapping[str, Value]:
    """Returns the properties that give a scene, node or output format a view, for `write`.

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
    return {"display_settings.display_device": view.display, "display_settings.emulation": emulation, **{f"view_settings.{name}": value for name, value in settings.items()}}


# --- [CONFIGURATION]


def bundled_config() -> Outcome[Path]:
    """Finds the configuration file included with Blender."""
    override = (Path(root) for root in (os.environ.get("BLENDER_SYSTEM_DATAFILES", ""),) if root)
    roots = (Path(root) / "datafiles" for kind in ("LOCAL", "SYSTEM") if (root := bpy.utils.resource_path(kind)))
    files = (directory / _FOLDER / _FILE for directory in chain(override, roots))
    return option.of_optional(next(filter(Path.is_file, files), None)).to_result_with(lambda: Fault.of(Reason.ABSENT, _FOLDER, member=_FILE))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NO_LOOK", "ColorspaceName", "ConfigView", "EmulationMode", "UserConfig", "bundled_config", "display_view", "display_view_properties", "image_editor_view", "sample_curves", "working_space"]
