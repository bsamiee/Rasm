"""Render looks compared on a single registered source photograph."""

from functools import partial
from itertools import islice
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq

from rasm.blender.data import Identity
from rasm.blender.render import Tiled
from rasm.blender.ui import Metrics, SlicePicture, SliceView
from rasm.records import ContentHash, Fault, Outcome, Reason

from ..catalog import stacks, tiles
from .results import shown_slot


_LOOKS: Final = tuple(islice(stacks.looks.items(), 6))


def _candidates(scene: bpy.types.Scene) -> tuple[tuple[str | None, Tiled], ...]:
    effects = scene.compositor_effects
    return ((None, effects[-1].name if effects else ()), *_LOOKS)


def _slot(area: int, stem: str | None) -> str:
    return f"Proof {area} {stem or 'Current'}"


def proof_revision(identity: Identity, context: bpy.types.Context) -> Option[ContentHash]:
    """Captured source for the native slot displayed in the Image Editor."""
    match context.scene, context.space_data:
        case bpy.types.Scene() as scene, bpy.types.SpaceImageEditor(image=image):
            slot = shown_slot(scene, image)
            return tiles.proxy_key(identity, scene, slot=slot) if slot is not None else NOTHING
        case _:
            return NOTHING


def _pictures(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[SlicePicture[tuple[str | None, ContentHash]], ...]]:
    match proof_revision(identity, context), context.scene, context.area, context.region:
        case Some(revision), bpy.types.Scene() as scene, bpy.types.Area() as area, bpy.types.Region() as region:
            candidates = _candidates(scene)
            side = max(1, round(min(region.width, Metrics.read().preview * 3)))
            scope = area.as_pointer()
            pictures = tuple(
                SlicePicture(key=(stem, revision), label=stem or "Current", pixels=sample.pixels)
                for stem, record in candidates
                for sample in tiles.sample(identity, scene, _slot(scope, stem), record, side=side).to_list()
            )
            return Ok(pictures if len(pictures) == len(candidates) else ())
        case _:
            return Error(Fault.of(Reason.UNMET, "Compare Render Looks", member="latest captured Render Result in the Image Editor"))


def _choose(identity: Identity, context: bpy.types.Context, key: tuple[str | None, ContentHash]) -> Outcome[None]:
    stem, revision = key
    return (
        proof_revision(identity, context)
        .filter(lambda current: current == revision)
        .to_result_with(lambda: Fault.of(Reason.UNMET, "Compare Render Looks", member="render changed during comparison"))
        .bind(lambda _: Ok(None) if stem is None else stacks.applied_look(identity, context, stem, 100).map(lambda _: None))
    )


def _release(identity: Identity, scene: bpy.types.Scene, area: int) -> Outcome[None]:
    seq.iter(partial(tiles.released, identity, scene))((_slot(area, None), *(_slot(area, stem) for stem, _ in _LOOKS)))
    return Ok(None)


proof: Final = SliceView(key="compare_render_looks", read=_pictures, choose=_choose, release=Some(_release), refreshes=(tiles.changed,))


__all__ = ["proof", "proof_revision"]
