"""Wheel build hook generating the OpenEXR stubs with pybind11-stubgen from the OpenEXR the build environment holds."""

from pathlib import Path
from tempfile import TemporaryDirectory
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from pybind11_stubgen import main

# --- [CONSTANTS] ------------------------------------------------------------------------

_MODULE = "OpenEXR"
_SUFFIX = "-stubs"

# --- [COMPOSITION] ----------------------------------------------------------------------


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Generates the stubs into a folder the build holds, then places it as the wheel's `OpenEXR-stubs` package, editable installs included."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        self.generated = TemporaryDirectory()
        main((_MODULE, "--output-dir", self.generated.name, f"--root-suffix={_SUFFIX}"))
        root = Path(self.generated.name, f"{_MODULE}{_SUFFIX}")
        placed = {str(root): root.name}
        build_data.update(force_include=placed, force_include_editable=placed)

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        self.generated.cleanup()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StubsHook"]
