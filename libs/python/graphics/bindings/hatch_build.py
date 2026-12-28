"""Packs what CMake projects build into the distributions of a package, or the listing of a library alone. Packages that ship any of it link this file."""

from collections.abc import Iterable, Sequence
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import sysconfig
from tempfile import TemporaryDirectory
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import mac_platforms

# --- [TYPES] ----------------------------------------------------------------------------


class NativeBuildHook(BuildHookInterface[BuilderConfig]):
    """Adds the files of CMake projects where this checkout or source distribution holds them, under the names of their projects, by which one library finds another beside it.

    The manifest states:
    - `projects`, `configuration`: Projects to pack, and the preset that builds them, or one for each system by its name in `sys.platform`
    - `platforms`: Systems and processors their files are for, as `linux-x86_64`, left out where they fit any
    - `folder`: Where the package looks for them, its root if left out
    - `files`: Files and folders each project has to write, `{}` for its name, a library and its listing if left out
    - `headers`, `exports`: Folders the first library is listed from where nothing is built, its own first, and what its functions open with

    A project that builds `<project>-processor` where there is no Metal has that packed as its library.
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
        projects: Sequence[str] = self.config["projects"]
        listing, platforms = f"{projects[0]}.json", self.config.get("platforms", ())
        built = not platforms or os.environ.get("WHEEL_PLATFORM", f"{sys.platform}-{platform.machine()}".lower()) in platforms
        needed = self.config.get("files", ({"darwin": "lib{}.dylib", "win32": "{}.dll"}.get(sys.platform, "lib{}.so"), "{}.json"))
        root = next((root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file()), None)
        if version != "standard":
            if root is not None:
                try:
                    build_data["force_include_editable"] = self._listed(root / "libs/cpp", listing) if "headers" in self.config else self._written(root, projects, needed)
                except (OSError, subprocess.CalledProcessError) as error:
                    self.app.display_warning(f"This install holds no {listing}, so nothing that reads it works. {error}")
            return
        held = {file: Path(self.root, self._folder, file) for file in ([form.format(project) for project in projects for form in needed] if built else [listing])}
        if root is not None:
            placed = self._written(root, projects, needed) if built else self._listed(root / "libs/cpp", listing)
            self.build_config.build_force_include.update(placed)
            sources: Iterable[Path] = map(Path, placed)
        elif missing := [file for file, source in held.items() if not source.exists()]:
            raise FileNotFoundError(f"This source distribution holds no {', '.join(missing)}. Build it on {' or '.join(platforms) or 'any platform'}, or build the wheel from a checkout")
        else:
            build_data["artifacts"] = [(self._folder / file).as_posix() for file in (*(f"*{project}.*" for project in projects), *held)]
            sources = held.values()
        if built and platforms and self.target_name == "wheel":
            build_data.update(pure_python=False, tag=f"py3-none-{self._system(sources)}")

    @property
    def _folder(self) -> Path:
        return Path(self.config.get("folder", "."))

    def _placed(self, name: str, /) -> str:
        """Finds where the distribution being built holds a file, a wheel under the import path of the package."""
        return Path(self.build_config.get_distribution_path(f"./{(self._folder / name).as_posix()}")).as_posix()

    @staticmethod
    def _system(files: Iterable[Path], /) -> str:
        """Names the oldest system the libraries load on, by the deployment target of their build on macOS and by the symbols they read on Linux."""
        match sys.platform, os.environ.get("MACOSX_DEPLOYMENT_TARGET", "").split("."):
            case "darwin", [str(major), *rest] if major:
                return next(mac_platforms((int(major), int(rest[0]) if rest else 0)))
            case "darwin", _:
                return next(mac_platforms())
            case "linux", _:
                versions = {(int(major), int(minor)) for file in files if file.suffix == ".so" for major, minor in re.findall(rb"GLIBC_(\d+)\.(\d+)", file.read_bytes())}
                return "_".join(("manylinux", *map(str, max((2, 17), *versions)), platform.machine()))
            case _:
                return re.sub(r"\W", "_", sysconfig.get_platform())

    def _written(self, root: Path, projects: Sequence[str], needed: Sequence[str], /) -> dict[str, str]:
        """Places what the build of each project wrote, with the shaders and pipelines a library may have."""
        preset = self.config["configuration"]
        build = root / ".artifacts" / "cmake" / (preset if isinstance(preset, str) else preset[sys.platform])
        names = {project: next((name for name in (project, f"{project}-processor") if all((build / project / form.format(name)).exists() for form in needed)), None) for project in projects}
        if missing := [project for project, name in names.items() if name is None]:
            files = ", ".join(form.format(project) for project in missing for form in needed)
            raise FileNotFoundError(f"No build wrote all of {files}. Run {' and '.join(f'`nx build {project} -c {build.name}`' for project in missing)}")
        forms = (*needed, "{}.metallib", "{}.mtl4archive")
        return {str(source): self._placed(form.format(project)) for project, name in names.items() for form in forms if (source := build / project / form.format(name)).exists()}

    def _listed(self, include: Path, name: str, /) -> dict[str, str]:
        """Lists a library from its declarations, compiling no shader, and places the listing."""
        self._scratch = TemporaryDirectory()
        listing = Path(self._scratch.name, name)
        environment = {**os.environ, "LISTING_EXPORTS": " ".join(self.config.get("exports", ()))}
        subprocess.run((include / "graphics/shading/listing/listing.sh", listing, include, *self.config["headers"]), check=True, env=environment)
        return {str(listing): self._placed(name)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
