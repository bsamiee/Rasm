"""Packs what CMake projects build into the distributions of a package, or the listing of a library alone. Packages that ship any of it link this file."""

from collections.abc import Mapping, Sequence
import os
from pathlib import Path
import platform
import subprocess
import sys
from tempfile import TemporaryDirectory
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import mac_platforms

# --- [TYPES] ----------------------------------------------------------------------------


class NativeBuildHook(BuildHookInterface[BuilderConfig]):
    """Adds the files of CMake projects where this checkout or source distribution holds them, `denoiser` for the project `<owner>-denoiser`.

    The manifest states:
    - `projects`, `configuration`: Projects to pack, and the preset that builds them, or one for each system by its name in `sys.platform`
    - `platform`: The one platform their files are for, left out where they fit any
    - `folder`: Where the package looks for them, its root if left out
    - `files`: Files and folders each project has to write, `{}` for its name, a library and its listing if left out
    - `headers`, `exports`: Folders the first library is listed from where nothing is built, its own first, and what its functions open with
    """

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        """Packages one native build as a platform wheel, or the listing alone as a wheel for any platform, which `WHEEL_PLATFORM=any` asks for where both build.

        An editable install gets the listing in its environment, or the files where no library is packed, at the place a wheel holds them, and a warning where it goes without.
        A source distribution takes the file behind a link, as this one is to the packages that ship a library.

        Raises:
            FileNotFoundError: No build wrote a file, or a source distribution made on another platform lacks it.
        """
        match build_data:
            case {"force_include": dict() as included}:
                build_data["force_include"] = {str(Path(str(source)).resolve()): place for source, place in included.items()}
        names = {project: project.partition("-")[2] for project in self.config["projects"]}
        listing = f"{next(iter(names.values()))}.json"
        built = self.config.get("platform") in {None, os.environ.get("WHEEL_PLATFORM", f"{sys.platform}-{platform.machine()}")}
        needed = self.config.get("files", ("lib{}.dylib", "{}.json"))
        root = next((root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file()), None)
        if version != "standard":
            if root is not None:
                try:
                    build_data["force_include_editable"] = self._listed(root / "libs/cpp", listing) if "headers" in self.config else self._written(root, names, needed)
                except (OSError, subprocess.CalledProcessError) as error:
                    self.app.display_warning(f"This install holds no {listing}, so nothing that reads it works. {error}")
            return
        if built and "platform" in self.config and self.target_name == "wheel":
            build_data.update(pure_python=False, tag=f"py3-none-{next(mac_platforms(self._oldest_system()))}")
        if root is not None:
            self.build_config.build_force_include.update(self._written(root, names, needed) if built else self._listed(root / "libs/cpp", listing))
            return
        held = [form.format(name) for name in names.values() for form in needed] if built else [listing]
        missing = [file for file in held if not Path(self.root, self._folder, file).exists()]
        if missing:
            raise FileNotFoundError(f"This source distribution holds no {', '.join(missing)}. Build it on {self.config.get('platform', 'any platform')}, or build the wheel from a checkout")
        build_data["artifacts"] = [(self._folder / file).as_posix() for file in (*(f"*{name}.*" for name in names.values()), *held)]

    @property
    def _folder(self) -> Path:
        return Path(self.config.get("folder", "."))

    def _placed(self, name: str, /) -> str:
        """Finds where the distribution being built holds a file, a wheel under the import path of the package."""
        return Path(self.build_config.get_distribution_path(f"./{(self._folder / name).as_posix()}")).as_posix()

    @staticmethod
    def _oldest_system() -> tuple[int, int] | None:
        """Oldest macOS the libraries load on, the deployment target their build read, or this machine's version without one."""
        match os.environ.get("MACOSX_DEPLOYMENT_TARGET", "").split("."):
            case [str(major), *rest] if major:
                return int(major), int(rest[0]) if rest else 0
            case _:
                return None

    def _written(self, root: Path, names: Mapping[str, str], needed: Sequence[str], /) -> dict[str, str]:
        """Places what the build of each project wrote, with the shaders and pipelines a library may have."""
        preset = self.config["configuration"]
        build = root / ".artifacts" / "cmake" / (preset if isinstance(preset, str) else preset[sys.platform])
        missing = [(project, form.format(project)) for project in names for form in needed if not (build / project / form.format(project)).exists()]
        if missing:
            raise FileNotFoundError(f"No build wrote {', '.join(file for _, file in missing)}. Run {' and '.join(f'`nx build {project} -c {build.name}`' for project in dict(missing))}")
        placed = {build / project / form.format(project): form.format(name) for project, name in names.items() for form in (*needed, "{}.metallib", "{}.mtl4archive")}
        return {str(source): self._placed(place) for source, place in placed.items() if source.exists()}

    def _listed(self, include: Path, name: str, /) -> dict[str, str]:
        """Lists a library from its declarations, compiling no shader, and places the listing."""
        self._scratch = TemporaryDirectory()
        listing = Path(self._scratch.name, name)
        environment = {**os.environ, "LISTING_EXPORTS": " ".join(self.config.get("exports", ()))}
        subprocess.run((include / "graphics/shading/listing/listing.sh", listing, include, *self.config["headers"]), check=True, env=environment)
        return {str(listing): self._placed(name)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
