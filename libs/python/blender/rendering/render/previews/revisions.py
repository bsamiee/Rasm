"""Record scene revisions and the view and compositor settings visible to previews."""

from contextlib import nullcontext
from itertools import count
from typing import Final

import bpy
import msgspec

from rasm.addons.lifecycle.resources import Resource
from rasm.compositing.effects.inputs import read_value
from rasm.datablocks.rna.values import Value
from rasm.image_data.color.management import working_space
from rasm.nodes.trees.keys import runtime_properties
from rasm.nodes.trees.sockets import interface_sockets

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewState(msgspec.Struct, frozen=True, kw_only=True):
    """Current scene and effect inputs without deep graph or image reads."""

    revision: int
    scene_uid: int
    frame: float
    slot: int | None
    color_config: tuple[str, ...]
    view_settings: tuple[Value, ...]
    active_effect_sockets: tuple[tuple[str, bool, bool, int, tuple[tuple[str, Value], ...]], ...]


class SceneRevisions:
    """Per-registration scene revisions advanced by preview invalidation events."""

    __slots__ = ("_baseline", "_clock", "_scenes")

    def __init__(self) -> None:
        """Starts with no scene updates."""
        self._clock = count(1)
        self._baseline = 0
        self._scenes: dict[int, int] = {}

    def revision(self, scene: bpy.types.Scene, /) -> int:
        """Returns the last revision affecting the scene."""
        return self._scenes.get(scene.session_uid, self._baseline)

    def advance(self, scene: bpy.types.Scene | None = None, /) -> None:
        """Invalidates one scene or all scenes after a file or history event."""
        match scene:
            case None:
                self._baseline = next(self._clock)
                self._scenes.clear()
            case _:
                self._scenes[scene.session_uid] = next(self._clock)

    def fingerprint(self, scene: bpy.types.Scene, /, *, slot: int | None = None) -> PreviewState:
        """Reads direct scene state and its latest revision for a preview cache key."""
        display = scene.display_settings
        view = scene.view_settings
        colorspace = bpy.data.colorspace
        working = working_space()
        render_image = scene.render_image
        active_slot = slot if slot is not None else (render_image.render_slots.active_index if render_image is not None and render_image.render_slots.active is not None else None)
        view_tuple: tuple[Value, ...] = (
            display.display_device,
            display.emulation,
            view.view_transform,
            view.look,
            view.exposure,
            view.gamma,
            view.use_curve_mapping,
            view.use_white_balance,
            view.white_balance_temperature,
            view.white_balance_tint,
        )
        active_effects = tuple(effect_socket_summary(entry) for entry in scene.compositor_effects if entry.enable_for_preview or entry.enable_for_render)
        return PreviewState(
            revision=self.revision(scene),
            scene_uid=scene.session_uid,
            frame=scene.frame_current_final,
            slot=active_slot,
            color_config=(colorspace.ocio_config_source, colorspace.ocio_config_path, working.name, working.interop_id or ""),
            view_settings=view_tuple,
            active_effect_sockets=active_effects,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def effect_socket_summary(entry: bpy.types.SceneCompositorEffect) -> tuple[str, bool, bool, int, tuple[tuple[str, Value], ...]]:
    """Reads an effect's live inputs by native interface identifier."""
    group = entry.node_group
    sockets = (
        tuple((socket.identifier, value) for socket in interface_sockets(group, "INPUT") for value in runtime_properties(entry, f"inputs.{socket.identifier}").bind(read_value).to_option().to_list())
        if group is not None
        else ()
    )
    return entry.name, entry.enable_for_render, entry.enable_for_preview, group.session_uid if group is not None else 0, sockets


# --- [COMPOSITION] ----------------------------------------------------------------------

REVISIONS: Final = Resource[SceneRevisions](made=lambda _addon: nullcontext(SceneRevisions()))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["REVISIONS", "PreviewState", "SceneRevisions"]
