"""Paths and runtime-scene policy for extension handlers."""

from collections.abc import Callable
from pathlib import Path

import bpy
from expression import Option, option

from rasm.addons.lifecycle.identity import Identity
from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def runtime(identity: Identity, scene: bpy.types.Scene, /) -> bool:
    """Whether a scene a callback received is a runtime scene holding the extension's manifest ID as its mark."""
    return scene.is_runtime_data and identity.manifest.id in scene


def located(body: Callable[[Option[Path]], Outcome[None]], path: str, /) -> Outcome[None]:
    """Passes the path a load or save handler receives to body, Nothing for the startup file's empty path."""
    return body(option.of_optional(path or None).map(Path))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["located", "runtime"]
