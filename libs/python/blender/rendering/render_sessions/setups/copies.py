"""Render set membership and scene copies."""

from collections.abc import Iterable
from contextlib import ExitStack
from functools import partial

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty
from rasm.addons.commands.results import Answer, Done, tallied, Unchanged
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.writes import assigned
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_sessions.setups.members import Members, OWNERSHIP

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MEMBERSHIP]


def shown(source: bpy.types.Scene, replaced: Iterable[bpy.types.Scene]) -> None:
    """Shows source in every window showing a replaced scene."""

    def switched(window: bpy.types.Window) -> None:
        window.scene = source

    held = frozenset(replaced)
    seq.iter(switched)(window for manager in bpy.data.window_managers for window in manager.windows if window.scene in held)


def removed(owner: bpy.types.Scene | tuple[bpy.types.Scene, bpy.types.ViewLayer]) -> Outcome[None]:
    """Removes a member scene, or a view layer from its scene."""
    match owner:
        case bpy.types.Scene() as scene:
            return catch(bpy.data.scenes.remove, exception=RuntimeError)(scene).map_error(partial(Fault.of, BlenderReason.REFUSED, scene))
        case (scene, layer):
            return catch(scene.view_layers.remove, exception=RuntimeError)(layer).map_error(partial(Fault.of, BlenderReason.REFUSED, layer))


def added(members: Members, source: bpy.types.Scene, name: str, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Scene]:
    """Copies source as retained member under name, the host suffixing a taken name."""

    def copied() -> Outcome[bpy.types.Scene]:
        refused = partial(Fault.of, BlenderReason.REFUSED, source, member="copy")
        return catch(source.copy, exception=RuntimeError)().map_error(refused).bind(lambda scene: option.of_optional(scene).to_result_with(refused))

    return OWNERSHIP.acquire(members.identity.manifest.id, copied, filled=lambda scene: assigned(scene, {("name",): name}).map(lambda _: scene), scope=scope, source=Some(source))


def dropped(source: bpy.types.Scene, scenes: tuple[bpy.types.Scene, ...]) -> Outcome[Done]:
    """Shows source in place of copied members, then removes them, noting each removal."""
    shown(source, scenes)
    edits = tuple(removed(scene).map(lambda _: name) for scene in scenes for name in (scene.name,))
    return tallied(edits, tuple(("INFO", f"Removed {name}") for edit in edits for name in edit.to_option().to_list()))


# --- [COMMANDS]


def render_set_add(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Copies the source scene as a new member."""
    return members.copies(call.context).bind(lambda scenes: added(members, scenes[0], f"{scenes[0].name} {len(scenes)}")).map(lambda scene: Done(notes=(("INFO", f"Added {scene.name}"),)))


def render_set_adopt(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Adds unmarked scenes to the source render sets."""

    def joined_scenes(source: bpy.types.Scene) -> Outcome[Answer]:
        sources = frozenset(scene for _, mark in OWNERSHIP.blocks(members.identity.manifest.id) for scene in mark.source.to_list())
        unmarked = tuple(
            scene for scene in bpy.data.scenes if scene != source and scene not in sources and not scene.is_runtime_data and OwnershipTag.read(members.identity.manifest.id, scene).is_none()
        )
        edits = tuple(
            OwnershipTag(key=OWNERSHIP.key, source=Some(source)).write(members.identity.manifest.id, scene).bind(lambda _: assigned(scene, {("use_fake_user",): True})).map(lambda _: scene)
            for scene in unmarked
        )
        return tallied(edits, tuple(("INFO", f"Adopted {scene.name}") for edit in edits for scene in edit.to_option().to_list())) if edits else Ok(Unchanged(reason="No unmarked scene to adopt"))

    return members.source(call.context).bind(joined_scenes)


def render_set_restore(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Removes copied members and shows the source scene."""

    def restored(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[Answer]:
        source, *copies = scenes
        return dropped(source, tuple(copies)) if copies else Ok(Unchanged(reason=f"{source.name} holds no copied render set"))

    return members.copies(call.context).bind(restored)


def render_set_remove(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Removes the active copied member."""

    def remove_active(source: bpy.types.Scene) -> Outcome[Answer]:
        match call.context.scene:
            case bpy.types.Scene() as scene if scene in {copy for copy, _ in OWNERSHIP.blocks(members.identity.manifest.id, source=source)}:
                return dropped(source, (scene,))
            case _:
                return Error(Fault.of(Reason.ABSENT, call.context.scene, member=OWNERSHIP.key))

    return members.source(call.context).bind(remove_active)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["render_set_add", "render_set_adopt", "render_set_remove", "render_set_restore"]
