"""Whether a preview still shows its scene: how often the scene changed, and what else its picture depends on."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from itertools import count
from typing import Final

import bpy
from expression import Ok, option
from expression.collections import seq

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.trees.keys import runtime_properties
from rasm.nodes.trees.links import interface_sockets
from rasm.records.faults import Outcome
from rasm.render.execution.render import private_scenes

# --- [TYPES] ----------------------------------------------------------------------------


class SceneRevisions:
    """How often each scene changed, by its edits, renders and frames, as an add-on hears of them. A private scene never changes."""

    __slots__ = ("_baseline", "_clock", "_scenes", "changed")

    def __init__(self) -> None:
        """Starts before the first change."""
        self.changed = RedrawSignal()
        self._clock = count(1)
        self._baseline = 0
        self._scenes: dict[int, int] = {}

    def revision(self, scene: bpy.types.Scene, /) -> int:
        """Returns the number of the last change of a scene."""
        return self._scenes.get(scene.session_uid, self._baseline)

    def advance(self, scene: bpy.types.Scene | None = None, /) -> Outcome[None]:
        """Counts a change of one scene, or of all after another file or an undo step, and tells who follows `changed`."""
        if scene is None:
            self._baseline = next(self._clock)
            self._scenes.clear()
        else:
            self._scenes[scene.session_uid] = next(self._clock)
        return self.changed.fired()

    def fingerprint(self, scene: bpy.types.Scene, /) -> tuple[object, ...]:
        """Reads what a picture of a scene depends on without a deep read: its last change, frame, slot and view, the color configuration, and the live inputs of its effects."""
        display, view, colorspace, image = scene.display_settings, scene.view_settings, bpy.data.colorspace, scene.render_image
        return (
            self.revision(scene),
            scene.session_uid,
            scene.frame_current_final,
            None if image is None or image.render_slots.active is None else image.render_slots.active_index,
            (colorspace.ocio_config_source, colorspace.ocio_config_path, colorspace.working_space, colorspace.working_space_interop_id),
            (display.display_device, display.emulation, view.view_transform, view.look, view.exposure, view.gamma, view.use_curve_mapping),
            (view.use_white_balance, view.white_balance_temperature, view.white_balance_tint),
            tuple(_effect_state(entry) for entry in scene.compositor_effects if entry.enable_for_preview or entry.enable_for_render),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _effect_state(entry: bpy.types.SceneCompositorEffect, /) -> tuple[object, ...]:
    """Reads an effect's flags, group and live inputs by their interface identifiers."""
    group = entry.node_group
    inputs = (
        (socket.identifier, value)
        for tree in option.of_optional(group).to_list()
        for socket in interface_sockets(tree, "INPUT")
        for held in runtime_properties(entry, f"inputs.{socket.identifier}").to_option().to_list()
        for value in Descriptor.resolve(held, "value", bpy.types.Property).map(lambda descriptor, held=held: descriptor.read(held)).to_option().to_list()
    )
    return entry.name, entry.enable_for_render, entry.enable_for_preview, None if group is None else group.session_uid, *inputs


@contextmanager
def _revisions(addon: Addon, /) -> Generator[SceneRevisions]:
    held, handlers = SceneRevisions(), bpy.app.handlers

    def edited(scene: bpy.types.Scene, *_: object) -> Outcome[None]:
        return Ok(None) if scene.session_uid in private_scenes() else held.advance(scene)

    def replaced() -> Outcome[None]:
        return held.advance()

    hooks = (
        Handler(handlers.depsgraph_update_post, when_updated((bpy.types.ID,), edited)),
        *(Handler(event, edited) for event in (handlers.render_complete, handlers.render_cancel, handlers.render_post, handlers.frame_change_post, handlers.animation_playback_post)),
        *(Handler(event, replaced) for event in (handlers.load_post, handlers.undo_post, handlers.redo_post)),
    )
    with ExitStack() as scope:
        seq.iter(lambda hook: addon.log.faults(scope.enter_context(hook.held(addon))))(hooks)
        yield held


# --- [COMPOSITION] ----------------------------------------------------------------------

REVISIONS: Final = Resource[SceneRevisions](made=_revisions)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["REVISIONS"]
