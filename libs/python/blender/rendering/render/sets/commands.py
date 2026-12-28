"""Commands on render sets: copy a scene, make one for each camera, share contents and settings, and turn scenes into view layers."""

from collections.abc import Iterable
from contextlib import ExitStack
from functools import partial
from typing import Annotated

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch

from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.objects.collections import change_members
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.transactions import commit
from rasm.render.execution.engines import samples
from rasm.render.sets.members import Category, Form, Members, MemberScope, Owner, OWNERSHIP
from rasm.render.view_layers.selection import rendered_layers

# --- [TYPES] ----------------------------------------------------------------------------


class Converting(bpy.types.PropertyGroup):
    """Target form of render set conversion."""

    form: Annotated[str, bpy.props.EnumProperty(name="Render Sets", items=enum_items(Form), default=Form.COPIES.name)]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SCENES]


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


def added(members: Members, source: bpy.types.Scene, name: str, scope: ExitStack | None = None) -> Outcome[bpy.types.Scene]:
    """Copies source as retained member under name, the host suffixing a taken name."""

    def copied() -> Outcome[bpy.types.Scene]:
        refused = partial(Fault.of, BlenderReason.REFUSED, source, member="copy")
        return catch(source.copy, exception=RuntimeError)().map_error(refused).bind(lambda scene: option.of_optional(scene).to_result_with(refused))

    return OWNERSHIP.acquire(members.addon.manifest.id, copied, fill=lambda scene: write(scene, {"name": name}).map(lambda _: scene), scope=scope, source=source)


def dropped(source: bpy.types.Scene, scenes: tuple[bpy.types.Scene, ...]) -> Outcome[OperatorResult]:
    """Shows source in place of copied members, then removes them, noting each removal."""
    shown(source, scenes)
    edits = tuple(removed(scene).map(lambda _: name) for scene in scenes for name in (scene.name,))
    return Finished.of(edits, reports=tuple(("INFO", f"Removed {name}") for edit in edits for name in edit.to_option().to_list()))


def render_set_add(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Copies the source scene as a new member."""
    return members.copies(call.context).bind(lambda scenes: added(members, scenes[0], f"{scenes[0].name} {len(scenes)}")).map(lambda scene: Finished(reports=(("INFO", f"Added {scene.name}"),)))


def render_set_adopt(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Adds unmarked scenes to the source render sets."""

    def joined_scenes(source: bpy.types.Scene) -> Outcome[OperatorResult]:
        sources = frozenset(scene for _, mark in OWNERSHIP.blocks(members.addon.manifest.id) if (scene := mark.source) is not None)
        unmarked = tuple(scene for scene in bpy.data.scenes if scene != source and scene not in sources and not scene.is_runtime_data and OwnershipTag.read(members.addon.manifest.id, scene).is_none())
        edits = tuple(
            OwnershipTag(key=OWNERSHIP.key, source=source).write(members.addon.manifest.id, scene).bind(lambda _: write(scene, {"use_fake_user": True})).map(lambda _: scene) for scene in unmarked
        )
        return Finished.of(edits, unchanged="No unmarked scene to adopt", reports=tuple(("INFO", f"Adopted {scene.name}") for edit in edits for scene in edit.to_option().to_list()))

    return members.source(call.context).bind(joined_scenes)


def render_set_restore(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Removes copied members and shows the source scene."""

    def restored(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[OperatorResult]:
        source, *copies = scenes
        return dropped(source, tuple(copies)) if copies else Ok(Cancelled(reason=f"{source.name} holds no copied render set"))

    return members.copies(call.context).bind(restored)


def render_set_remove(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Removes the active copied member."""

    def remove_active(source: bpy.types.Scene) -> Outcome[OperatorResult]:
        match call.context.scene:
            case bpy.types.Scene() as scene if scene in {copy for copy, _ in OWNERSHIP.blocks(members.addon.manifest.id, source=source)}:
                return dropped(source, (scene,))
            case _:
                return Error(Fault.of(Reason.ABSENT, call.context.scene, member=OWNERSHIP.key))

    return members.source(call.context).bind(remove_active)


# --- [CAMERAS]


def camera_sets(members: Members, context: bpy.types.Context, /) -> Outcome[tuple[bpy.types.Scene, ...]]:
    """Gives each camera of the source scene that no member renders a member of its own, a copy of the source named after the camera.

    Members share every object and light, and each has its own effects, render slots and output settings. A source without a camera takes the first itself.

    Returns:
        The members that took a camera, none of them left behind when one fails.
    """

    def rendering(camera: bpy.types.Object, scene: bpy.types.Scene) -> Outcome[bpy.types.Scene]:
        unbound = {f"timeline_markers[{index}].camera": None for index in range(len(scene.timeline_markers))}
        return write(scene, {"camera": IdName.of(camera), **unbound}).map(lambda _: scene)

    def divided(scenes: tuple[bpy.types.Scene, ...], manager: bpy.types.WindowManager) -> Outcome[tuple[bpy.types.Scene, ...]]:
        source, rendered = scenes[0], frozenset(scene.camera for scene in scenes)
        waiting = tuple(item for item in source.objects if isinstance(item.data, bpy.types.Camera) and not item.hide_render and item not in rendered)
        own, others = (waiting[:1], waiting[1:]) if source.camera is None else ((), waiting)
        with ExitStack() as rollback:
            return commit(
                combined(
                    accumulated(write(source, {"camera": camera}, scope=rollback).map(lambda _: source) for camera in own),
                    accumulated(added(members, source, camera.name, rollback).bind(partial(rendering, camera)) for camera in others),
                    write(members.sets.struct(manager), {"form": Form.COPIES.name}, scope=rollback) if waiting else Ok(None),
                ).map(lambda taken, copies, _: (*taken, *copies)),
                rollback,
            )

    return combined(members.copies(context), context_member(context, bpy.types.WindowManager)).bind(divided)


def render_set_cameras(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Adds a render set for each camera of the scene."""
    return camera_sets(members, call.context).map(
        lambda taken: Finished(reports=(("INFO", f"{len(taken)} cameras have a render set of their own"),)) if taken else Cancelled(reason="Every camera has a render set")
    )


# --- [CONTENTS]


def share_contents(source: bpy.types.Scene, target: bpy.types.Scene, /) -> Outcome[int]:
    """Gives a scene the world of another, and links the collections and objects its scene collection lacks.

    Copied scenes share everything inside a collection already. What someone adds directly to one scene stays there until this runs, and nothing is unlinked.

    Returns:
        How many links the target took, its world among them.
    """
    held = source.collection
    return combined(change_members(target.collection, link=(*held.children, *held.objects)), write(target, {"world": source.world})).map(lambda linked, world: len(linked) + len(world))


def render_set_share_contents(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Links the world and the objects added to this scene to the other render sets."""

    def shared(source: bpy.types.Scene, owners: tuple[Owner, ...]) -> Outcome[OperatorResult]:
        targets = tuple(owner for owner in owners if isinstance(owner, bpy.types.Scene) and owner != source)
        return accumulated(share_contents(source, target) for target in targets).map(
            lambda counts: (
                Finished(reports=(("INFO", f"Linked to {sum(map(bool, counts))} render sets"),)) if any(counts) else Cancelled(reason="Every unlocked render set shows the same world and objects")
            )
        )

    return combined(context_member(call.context, bpy.types.Scene), MemberScope(members=members, owner_type=bpy.types.Scene, unlocked=True).owners(call.context)).bind(shared)


# --- [CONVERSION]


def render_set_convert(members: Members, call: Call[Converting]) -> Outcome[OperatorResult]:
    """Transfers membership between scenes and view layers."""
    form, context = Form[call.properties.form], call.context

    def switch(manager: bpy.types.WindowManager) -> Outcome[OperatorResult]:
        current = members.sets.struct(manager)
        if Form[current.form] is form:
            return Ok(Cancelled(reason=f"Render sets use {call.properties.form.lower()}"))
        with ExitStack() as rollback:

            def committed(names: tuple[str, ...], source: bpy.types.Scene, removed_scenes: tuple[bpy.types.Scene, ...]) -> Outcome[OperatorResult]:
                changed = write(current, {"form": form.name})
                if changed.is_error():
                    return changed.map(lambda _: Finished())
                rollback.pop_all()
                shown(source, removed_scenes)
                return accumulated(map(removed, removed_scenes)).map(lambda _: Finished(reports=tuple(("INFO", f"Created {name}") for name in names)))

            match form:
                case Form.LAYERS:

                    def layered(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[OperatorResult]:
                        source, *copies = scenes
                        return accumulated(transferred_layer(members, rollback, source, scene, layer) for scene in copies for layer in scene.view_layers).bind(
                            lambda names: committed(names, source, tuple(copies))
                        )

                    return members.copies(context).bind(layered)
                case Form.COPIES:
                    return members.source(context).bind(
                        lambda source: accumulated(transferred_scene(members, rollback, source, layer) for layer in rendered_layers(source)).bind(lambda names: committed(names, source, ()))
                    )

    return context_member(context, bpy.types.WindowManager).bind(switch)


def transferred_layer(members: Members, rollback: ExitStack, source: bpy.types.Scene, scene: bpy.types.Scene, layer: bpy.types.ViewLayer, /) -> Outcome[str]:
    """Copy the scene's render settings to a new view layer and retain its effective sample count."""
    name = scene.name if len(scene.view_layers) == 1 else f"{scene.name} {layer.name}"

    def filled(target: bpy.types.ViewLayer) -> Outcome[str]:
        rollback.callback(removed, (source, target))
        membership = members.scenes.struct(scene)
        return (
            Snapshot
            .capture(layer)
            .bind(lambda snapshot: snapshot.apply(target).outcome)
            .bind(lambda _: samples(scene, layer).map(lambda count: write(target, {"samples": count}).map(lambda _: None)).default_value(Ok(None)))
            .bind(lambda _: write(target, {"use": layer.use and membership.rendered}))
            .bind(lambda _: write(members.layers.struct(target), {"locked": membership.locked or members.layers.struct(layer).locked}))
            .map(lambda _: target.name)
        )

    return catch(source.view_layers.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, source, member=name)).bind(filled)


def transferred_scene(members: Members, rollback: ExitStack, source: bpy.types.Scene, selected: bpy.types.ViewLayer, /) -> Outcome[str]:
    """Create a scene for one layer, preserving its render and lock settings."""

    def retained_copy(scene: bpy.types.Scene) -> Outcome[str]:
        return (
            accumulated(removed((scene, layer)) for layer in tuple(scene.view_layers) if layer.name != selected.name)
            .bind(lambda _: write(members.scenes.struct(scene), {"locked": members.layers.struct(selected).locked, "rendered": selected.use}))
            .map(lambda _: scene.name)
        )

    return added(members, source, selected.name, rollback).bind(retained_copy)


# --- [SETTINGS]


def propagated(members: Members, edited: Owner) -> Outcome[Option[str]]:
    """Copies category edits to other unlocked members in one undo step."""

    def wrote(others: tuple[Owner, ...]) -> Outcome[Option[str]]:
        return accumulated(
            Snapshot.capture(edited, Some(selected)).bind(lambda source: accumulated((applied_edit := source.apply(other)).outcome.map(lambda _: applied_edit) for other in others if other != edited))
            for category, selected in members.categories.items()
            if isinstance(edited, category.root)
        ).map(lambda outcomes: Some("Edit Across Render Sets") if any(applied_edit.written for group in outcomes for applied_edit in group) else NOTHING)

    return MemberScope(members=members, owner_type=bpy.types.Scene if isinstance(edited, bpy.types.Scene) else bpy.types.ViewLayer, unlocked=True).owners(bpy.context).bind(wrote)


def render_set_sync(category: Category, members: Members, call: Call) -> Outcome[OperatorResult]:
    """Copies the source settings of a category to unlocked render sets."""
    context, reason = call.context, f"Unlocked render sets match source {category.title} settings"

    def wrote(source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[OperatorResult]:
        return members.transfers(category, source, targets).bind(
            lambda rows: (
                members.applied(source, targets).bind(lambda applied: Finished.of(applied, unchanged=reason, reports=(("INFO", f"Synced {len(applied.written)} {category.title} settings"),)))
                if any(rows)
                else Ok(Cancelled(reason=reason))
            )
        )

    return combined(members.captured(category, context), MemberScope(members=members, owner_type=category.root, unlocked=True).owners(context)).bind(wrote)


def render_set_unsync(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Restores the pre-sync settings of unlocked members, keeping records that fail to restore."""
    return (
        accumulated(
            MemberScope(members=members, owner_type=root, unlocked=True).owners(call.context).bind(lambda owners: accumulated(map(members.recovery.revert, owners)))
            for root in dict.fromkeys(category.root for category in members.categories)
        )
        .map(lambda groups: sum(report is not None for group in groups for report in group))
        .map(lambda count: Finished(reports=(("INFO", f"Restored {count} render set members"),)) if count else Cancelled(reason="No render set holds synced settings"))
    )


def render_set_lock(members: Members, call: Call) -> Outcome[OperatorResult]:
    """Toggles the sync lock of the active member, first syncing every category into a never-synced member it unlocks."""
    context = call.context

    def configured(owner: Owner) -> Outcome[None]:
        def synced_first() -> Outcome[None]:
            return accumulated(
                members.captured(category, context).bind(lambda source: members.applied(source, targets))
                for category in members.categories
                for targets in (tuple(owner.view_layers) if isinstance(owner, bpy.types.Scene) and category.root is bpy.types.ViewLayer else (owner,) if isinstance(owner, category.root) else (),)
                if targets
            ).map(lambda _: None)

        return members.recovery.pending(owner).bind(lambda synced: Ok(None) if synced else synced_first())

    def changed(owner: Owner) -> Outcome[OperatorResult]:
        record = members.membership(owner)
        unlocking = record.locked
        return (
            (configured(owner) if unlocking else Ok(None))
            .bind(lambda _: write(record, {"locked": not unlocking}))
            .map(lambda _: Finished(reports=(("INFO", f"{'Unlocked' if unlocking else 'Locked'} {owner.name}"),)))
        )

    def selected(form: Form) -> Outcome[OperatorResult]:
        match form:
            case Form.COPIES:
                return context_member(context, bpy.types.Scene).bind(changed)
            case Form.LAYERS:
                return context_member(context, bpy.types.ViewLayer).bind(changed)

    return members.form(context).bind(selected)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Converting",
    "camera_sets",
    "render_set_add",
    "render_set_adopt",
    "render_set_cameras",
    "render_set_convert",
    "render_set_lock",
    "render_set_remove",
    "render_set_restore",
    "render_set_share_contents",
    "render_set_sync",
    "render_set_unsync",
    "share_contents",
    "transferred_layer",
    "transferred_scene",
]
