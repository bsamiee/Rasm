"""Presets of the format a scene is written in."""

from typing import Final

import bpy
from expression import Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.presets import PresetList
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.settings.presets import Preset
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE, MOVIE = (Descriptor.of(bpy.types.Scene, path, bpy.types.PointerProperty) for path in ("render.image_settings", "render.ffmpeg"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _current(_addon: Addon, context: bpy.types.Context) -> Outcome[Snapshot]:
    """Reads the image settings of the context scene, with those of the encoder while it writes a movie."""
    return context_member(context, bpy.types.Scene).bind(lambda scene: Snapshot.capture(scene, Some((IMAGE, MOVIE) if scene.render.is_movie_format else (IMAGE,))))


def _applied(_addon: Addon, context: bpy.types.Context, stored: Snapshot) -> Outcome[OperatorResult]:
    return context_member(context, bpy.types.Scene).bind(lambda scene: Finished.of(stored.apply(scene), unchanged="Output format holds preset"))


def _matching(_addon: Addon, context: bpy.types.Context, stored: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
    return context_member(context, bpy.types.Scene).bind(lambda scene: accumulated(value.matches(scene) for value in stored))


# --- [COMPOSITION] ----------------------------------------------------------------------

FORMATS: Final = PresetList(preset=Preset(key="output_formats", decoder=msgspec.json.Decoder(Snapshot)), current=_current, apply=_applied, matches=_matching)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FORMATS"]
