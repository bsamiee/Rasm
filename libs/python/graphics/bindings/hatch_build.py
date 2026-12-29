"""Packs what CMake projects build into the distributions of a package, or the listing of a library alone. Packages that ship any of it link this file."""

from collections.abc import Iterable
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
    """Adds the files of CMake projects, under the names of their projects, by which one library finds another beside it.

    The manifest states:
    - `projects`, `configuration`: Projects to pack, and the preset that builds them, or one for each system by its name in `sys.platform`
    - `platforms`: Systems and processors their files are for, as `linux-x86_64`, left out where they fit any
    - `folder`: Where the package looks for them, its root if left out
    - `files`: Files and folders each project has to write, `{}` for its name, a library and its listing if left out
    - `documents`: Files under `libs/cpp` packed beside them as they are, which every install holds, as none of them needs a compiler
    - `headers`, `exports`: Folders the first library is listed from where none is packed, its own first, and what its functions open with

    A project that builds `<project>-processor` where there is no Metal has that packed as its library.
    """

    _scratch: TemporaryDirectory[str] | None = None

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        """Packages the libraries built for this platform as its wheel, and the listing alone in anything that fits every platform.

        A checkout makes the wheel of a platform. A source distribution holds the listing and no library, so what is built from it is the wheel for any,
        and an editable install gets the built libraries where available, otherwise the listing alone.
        A source distribution takes the file behind a link, as this one is to the packages that link it.

        Raises:
            OSError: No build wrote a file that is packed.
            CalledProcessError: The declarations of the library cannot be listed.
        """
        if isinstance(included := build_data["force_include"], dict):
            build_data["force_include"] = {str(Path(str(source)).resolve()): place for source, place in included.items()}
        projects, platforms = tuple(self.config["projects"]), self.config.get("platforms", ())
        listing, listed = f"{projects[0]}.json", "headers" in self.config
        root = next((root for root in Path(self.root).parents if (root / "CMakePresets.json").is_file()), None)
        if root is None:
            held = (listing,) if listed else tuple(form.format(project) for project in projects for form in self.config["files"])
            build_data["artifacts"] = [(self._folder / file).as_posix() for file in (*held, *(Path(document).name for document in self.config.get("documents", ())))]
            return
        placed = {str(root / "libs/cpp" / file): self._placed(Path(file).name) for file in self.config.get("documents", ())}
        target = os.environ.get("WHEEL_PLATFORM", f"{sys.platform}-{platform.machine()}".lower())
        system, _, machine = target.partition("-")
        native = self.target_name == "wheel" and target in platforms
        try:
            if native or not listed:
                placed |= self._written(root, projects, system, required=version == "standard" or not listed)
            if listed and self._placed(listing) not in placed.values():
                placed |= self._listed(root / "libs/cpp", listing)
        except (OSError, subprocess.CalledProcessError) as error:
            if version == "standard":
                raise
            self.app.display_warning(f"This install holds no {listing}, so nothing that reads it works. {error}")
        if version == "standard":
            self.build_config.build_force_include.update(placed)
        else:
            build_data["force_include_editable"] = placed
        if native and version == "standard":
            build_data.update(pure_python=False, tag=f"py3-none-{self._system(system, machine, map(Path, placed))}")

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        """Release the generated listing once Hatch has included it in the distribution."""
        if self._scratch is not None:
            self._scratch.cleanup()

    @property
    def _folder(self) -> Path:
        return Path(self.config.get("folder", "."))

    def _placed(self, name: str, /) -> str:
        """Finds where the distribution being built holds a file, a wheel under the import path of the package."""
        return Path(self.build_config.get_distribution_path(f"./{(self._folder / name).as_posix()}")).as_posix()

    @staticmethod
    def _system(system: str, machine: str, files: Iterable[Path], /) -> str:
        """Names the oldest system the libraries load on, by the deployment target of their build on macOS and by the symbols they read on Linux."""
        match system:
            case "darwin":
                major, minor, *_ = (os.environ.get("MACOSX_DEPLOYMENT_TARGET", "") + ".0").split(".")
                return next(mac_platforms((int(major), int(minor)) if major else None, arch=machine))
            case "linux":
                versions = ((int(major), int(minor)) for file in files if file.suffix == ".so" for major, minor in re.findall(rb"GLIBC_(\d+)\.(\d+)", file.read_bytes()))
                return "_".join(("manylinux", *map(str, max(versions, default=(2, 17))), machine))
            case "win32":
                return f"win_{machine}"
            case _:
                return re.sub(r"\W", "_", sysconfig.get_platform())

    def _written(self, root: Path, projects: tuple[str, ...], system: str, /, *, required: bool) -> dict[str, str]:
        """Places what the build of each project wrote, with the shaders and pipelines a library may have."""
        preset, needed = self.config["configuration"], self.config.get("files", ({"darwin": "lib{}.dylib", "win32": "{}.dll"}.get(system, "lib{}.so"), "{}.json"))
        build = root / ".artifacts" / "cmake" / (preset if isinstance(preset, str) else preset[system])
        names = {project: next((name for name in (project, f"{project}-processor") if all((build / project / form.format(name)).exists() for form in needed)), None) for project in projects}
        if required and (missing := [project for project, name in names.items() if name is None]):
            files = ", ".join(form.format(project) for project in missing for form in needed)
            raise FileNotFoundError(f"No build wrote all of {files}. Run {' and '.join(f'`nx build {project} -c {build.name}`' for project in missing)}")
        forms = (*needed, "{}.metallib", "{}.mtl4archive")
        return {str(source): self._placed(form.format(project)) for project, name in names.items() if name is not None for form in forms if (source := build / project / form.format(name)).exists()}

    def _listed(self, include: Path, name: str, /) -> dict[str, str]:
        """Lists a library from its declarations, compiling no shader, and places the listing. The tools it runs load their own libraries, not those a wrapper put before the interpreter's."""
        self._scratch = TemporaryDirectory()
        listing = Path(self._scratch.name, name)
        inherited = {name: value for name, value in os.environ.items() if name not in {"LD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH"}}
        environment = {**inherited, "LISTING_EXPORTS": " ".join(self.config.get("exports", ()))}
        subprocess.run((include / "data/parameters/listing/listing.sh", listing, include, *self.config["headers"]), check=True, env=environment)
        return {str(listing): self._placed(name)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
