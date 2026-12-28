"""Installing and restoring application view transforms."""

from collections.abc import Callable
from functools import cached_property, partial
from pathlib import Path
import shutil

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.image_data.color.configuration import bundled_config, COLOR_MANAGEMENT, CONFIG_FILE
from rasm.rasters.color.authoring import ConfigBuild
from rasm.rasters.color.processors import called, color_space, WorkingSpace
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, copy_files, make_folder

# --- [TYPES] ----------------------------------------------------------------------------


class ConfigView(msgspec.Struct, frozen=True, kw_only=True):
    """View transform an installation adds from its operation's process space."""

    name: str
    description: str
    transform: Callable[[], Outcome[PyOpenColorIO.Transform]]
    space: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
    display_space: str = PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY

    def view_transform(self, config: PyOpenColorIO.Config) -> Outcome[PyOpenColorIO.ViewTransform]:
        """Builds a scene-referred view around the operation's working space."""
        return combined(self.transform(), color_space(config, self.space).map(PyOpenColorIO.ColorSpace.getName)).map(
            lambda transform, space: PyOpenColorIO.ViewTransform(
                referenceSpace=PyOpenColorIO.REFERENCE_SPACE_SCENE,
                name=self.name,
                description=self.description,
                fromReference=PyOpenColorIO.GroupTransform([
                    PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_INTERCHANGE_SCENE, dst=space),
                    transform,
                    PyOpenColorIO.ColorSpaceTransform(src=space, dst=self.display_space),
                ]),
            )
        )


class ConfigInstall(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Application OCIO rows and views installed over Blender's bundled configuration."""

    build: ConfigBuild = msgspec.field(default_factory=ConfigBuild)
    views: tuple[ConfigView, ...] = ()
    destination: Path | None = None

    @property
    def folder(self) -> Path:
        """User configuration folder Blender reads on start in place of its bundled one."""
        return self.destination or Path(bpy.utils.user_resource("DATAFILES", path=COLOR_MANAGEMENT))

    @property
    def merged(self) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
        """Bundled configuration and the build with new and previously installed views."""
        earlier = self.folder / CONFIG_FILE

        def merged(config: PyOpenColorIO.Config) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
            def kept(rows: tuple[PyOpenColorIO.ViewTransform, ...], prior: PyOpenColorIO.Config | None) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
                build = msgspec.structs.replace(self.build, view_transforms=(*self.build.view_transforms, *rows))
                return (build.keeping(config, prior) if prior is not None else Ok(build)).map(lambda held: (config, held))

            return combined(
                accumulated(view.view_transform(config) for view in self.views), called(PyOpenColorIO.Config.CreateFromFile, earlier, str(earlier)) if earlier.is_file() else Ok(None)
            ).bind(kept)

        return bundled_config().bind(lambda path: called(PyOpenColorIO.Config.CreateFromFile, path, str(path))).bind(merged)

    @cached_property
    def installing(self) -> Operator[Empty]:
        """Command installing the build."""
        return Operator(form=Empty, run=self.install_config, options=frozenset())

    @cached_property
    def removing(self) -> Operator[Empty]:
        """Command restoring the configuration the first installation replaced."""
        return Operator(form=Empty, run=self.remove_config, options=frozenset())

    def install_config(self, call: Call[Empty]) -> Outcome[Done]:
        """Install extension view transforms read on restart."""
        return self.written(call.identity).map(lambda path: Done(notes=(("INFO", f"Installed {path}, restart Blender to read it"),)))

    def remove_config(self, call: Call[Empty]) -> Outcome[Done]:
        """Restore the color configuration the first installation replaced, read on restart."""
        return self.restored(call.identity).map(lambda path: Done(notes=(("INFO", f"Restored {path}, restart Blender to read it"),)))

    def written(self, identity: Identity) -> Outcome[Path]:
        """Installs the complete configuration Blender reads on restart."""
        folder = self.folder
        kept = folder / identity.manifest.id

        def staged(stage: Path) -> Outcome[object]:
            prior = kept if kept.is_dir() else folder
            return (
                self.merged
                .bind(lambda parts: parts[1].staged(parts[0], stage))
                .bind(lambda config: atomic_write(stage / CONFIG_FILE, config.serialize().encode()))
                .bind(lambda _: copy_files(((prior, stage / identity.manifest.id),)) if prior.is_dir() else make_folder(stage / identity.manifest.id))
            )

        return atomic_write(folder, staged).map(lambda folder: folder / CONFIG_FILE)

    def restored(self, identity: Identity) -> Outcome[Path]:
        """Restores the folder content the first installation replaced."""
        folder = self.folder
        kept = folder / identity.manifest.id
        if not kept.is_dir():
            return Error(Fault.of(Reason.ABSENT, folder, member=f"{identity.manifest.name} installation"))
        return (
            atomic_write(folder, lambda stage: copy_files(((kept, stage),)))
            if any(kept.iterdir())
            else catch(shutil.rmtree, exception=OSError)(folder).map(lambda _: folder).map_error(partial(Fault.of, Reason.UNWRITABLE, folder))
        )

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns install and restore commands."""
        return (self.installing, self.removing)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ConfigInstall", "ConfigView"]
