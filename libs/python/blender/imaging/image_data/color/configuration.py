"""Blender's OpenColorIO configuration, and one of the user's own installed over it."""

from collections.abc import Callable
from functools import partial
from itertools import chain
import os
from pathlib import Path
import shutil
from typing import Final

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.rasters.color.authoring import ConfigBuild
from rasm.rasters.color.processors import called, color_space, WorkingSpace
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, copy_files, make_folder

# --- [VALUES] ---------------------------------------------------------------------------

_FILE: Final = PyOpenColorIO.OCIO_CONFIG_DEFAULT_NAME + PyOpenColorIO.OCIO_CONFIG_DEFAULT_FILE_EXT
_FOLDER: Final = "colormanagement"

# --- [TYPES] ----------------------------------------------------------------------------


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
        return (
            atomic_write(folder, lambda stage: copy_files(((kept, stage),)))
            if any(kept.iterdir())
            else catch(shutil.rmtree, exception=OSError)(folder).map(lambda _: folder).map_error(partial(Fault.of, Reason.UNWRITABLE, folder))
        )

    def _merged(self) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
        earlier = self.folder / _FILE

        def read(path: Path) -> Outcome[PyOpenColorIO.Config]:
            return called(PyOpenColorIO.Config.CreateFromFile, path, str(path))

        def merged(config: PyOpenColorIO.Config) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
            def kept(rows: tuple[PyOpenColorIO.ViewTransform, ...], prior: PyOpenColorIO.Config | None) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
                build = msgspec.structs.replace(self.build, view_transforms=(*self.build.view_transforms, *rows))
                return (build.keeping(config, prior) if prior is not None else Ok(build)).map(lambda held: (config, held))

            return combined(accumulated(view.built(config) for view in self.views), read(earlier) if earlier.is_file() else Ok(None)).bind(kept)

        return bundled_config().bind(read).bind(merged)


# --- [OPERATIONS] -----------------------------------------------------------------------


def bundled_config() -> Outcome[Path]:
    """Finds the configuration file included with Blender."""
    override = (Path(root) for root in (os.environ.get("BLENDER_SYSTEM_DATAFILES", ""),) if root)
    roots = (Path(root) / "datafiles" for kind in ("LOCAL", "SYSTEM") if (root := bpy.utils.resource_path(kind)))
    files = (directory / _FOLDER / _FILE for directory in chain(override, roots))
    return option.of_optional(next(filter(Path.is_file, files), None)).to_result_with(lambda: Fault.of(Reason.ABSENT, _FOLDER, member=_FILE))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ConfigView", "UserConfig", "bundled_config"]
