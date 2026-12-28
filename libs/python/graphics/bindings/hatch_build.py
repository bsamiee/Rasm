"""Packs native libraries into the distributions of a package, each with what its build wrote beside it, or a listing alone. Packages that ship one link this file."""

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


class NativeLibraryHook(BuildHookInterface[BuilderConfig]):
    """Adds the libraries of CMake projects where this checkout or source distribution holds them, `denoiser` for the project `<owner>-denoiser`.

    The manifest states:
    - `projects`, `configuration`, `platform`: Projects to pack, the preset that builds them and the one platform it builds for
    - `folder`: Where the package looks for them, its root if left out
    - `beside`: Other files and folders of a build, by what follows `<project>-` in their names, which keep that name
    - `headers`, `exports`: Folders the first library is listed from where nothing is built, its own first, and what its functions open with
    """

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        """Packages one native build as a platform wheel, or the listing alone as a wheel for any platform, which `WHEEL_PLATFORM=any` asks for where both build.

        An editable install gets the listing in its environment, at the place a wheel holds it, and a warning where the declarations cannot be listed.
        A source distribution takes the file behind a link, as this one is to the packages that ship a library.

        Raises:
            FileNotFoundError: A source distribution made on another platform lacks the libraries of this one.
        """
        match build_data:
            case {"force_include": dict() as included}:
                build_data["force_include"] = {str(Path(str(source)).resolve()): place for source, place in included.items()}
        names = {project: project.partition("-")[2] for project in self.config["projects"]}
        listing = f"{next(iter(names.values()))}.json"
        root = next((root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file()), None)
        if version != "standard":
            if root is not None:
                try:
                    build_data["force_include_editable"] = {str(self._listed(root / "libs/cpp", listing)): self._placed(listing)}
                except (OSError, subprocess.CalledProcessError) as error:
                    self.app.display_warning(f"This install holds no {listing}, so nothing that reads it works. {error}")
            return
        native = self.config["platform"] == os.environ.get("WHEEL_PLATFORM", f"{sys.platform}-{platform.machine()}")
        if native and self.target_name == "wheel":
            build_data.update(pure_python=False, tag=f"py3-none-{next(mac_platforms(self._oldest_system()))}")
        if root is None:
            needed = [f"lib{name}.dylib" for name in names.values()] if native else []
            missing = [file for file in (listing, *needed) if not Path(self.root, self._folder, file).is_file()]
            if missing:
                raise FileNotFoundError(f"This source distribution holds no {', '.join(missing)}. Build it on {self.config['platform']}, or build the wheel from a checkout")
            build_data["artifacts"] = [(self._folder / file).as_posix() for file in (*(f"*{name}.*" for name in names.values()), *(f"{file}*" for file in self.config.get("beside", ())))]
            return
        build = root / ".artifacts" / "cmake" / self.config["configuration"]
        needed, found = (("lib{}.dylib", "{}.json"), ("{}.metallib", "{}.mtl4archive")) if native else ((), ())
        packed = {
            str(source): self._placed(place.format(name))
            for project, name in names.items()
            for form, place in {**{form: form for form in (*needed, *found)}, **{f"{{}}-{file}": file for file in self.config.get("beside", ())}}.items()
            if (source := build / project / form.format(project)).exists() or form in needed
        }
        listed = {} if native else {str(self._listed(root / "libs/cpp", listing)): self._placed(listing)}
        self.build_config.build_force_include.update(listed | packed)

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

    def _listed(self, include: Path, name: str, /) -> Path:
        """Lists a library from its declarations, compiling no shader."""
        self._scratch = TemporaryDirectory()
        listing = Path(self._scratch.name, name)
        environment = {**os.environ, "LISTING_EXPORTS": " ".join(self.config.get("exports", ()))}
        subprocess.run((include / "graphics/shading/listing/listing.sh", listing, include, *self.config["headers"]), check=True, env=environment)
        return listing


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
