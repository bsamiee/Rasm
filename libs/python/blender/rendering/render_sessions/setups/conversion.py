"""Transfer render set membership between scenes and view layers."""

from contextlib import ExitStack
from functools import partial
from typing import Annotated

import bpy
from expression import Ok, Some
from expression.extra.result import catch
from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned, written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, Fault, Outcome
from rasm.render_outputs.view_layers.selection import used
from rasm.render_sessions.execution.sample_counts import samples
from rasm.render_sessions.setups.copies import added, removed, shown
from rasm.render_sessions.setups.members import Form, Members

# --- [TYPES] ----------------------------------------------------------------------------


class Converting(bpy.types.PropertyGroup):
    """Target form of render set conversion."""

    form: Annotated[str, bpy.props.EnumProperty(name="Render Sets", items=enum_items(Form), default=Form.COPIES.name)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def render_set_convert(members: Members, call: Call[Converting]) -> Outcome[OperatorResult]:
    """Transfers membership between scenes and view layers."""
    form, context = Form[call.properties.form], call.context

    def switch(manager: bpy.types.WindowManager) -> Outcome[OperatorResult]:
        current = members.sets.struct(manager)
        if Form[current.form] is form:
            return Ok(Cancelled(reason=f"Render sets use {call.properties.form.lower()}"))
        with ExitStack() as rollback:

            def committed(names: tuple[str, ...], source: bpy.types.Scene, removed_scenes: tuple[bpy.types.Scene, ...]) -> Outcome[OperatorResult]:
                changed = assigned(current, {("form",): form.name})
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
                        lambda source: accumulated(transferred_scene(members, rollback, source, layer) for layer in used(source)).bind(lambda names: committed(names, source, ()))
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
            .bind(lambda _: samples(scene, layer).map(lambda count: written(target, ("samples",), count).map(lambda _: None)).default_value(Ok(None)))
            .bind(lambda _: assigned(target, {("use",): layer.use and membership.rendered}))
            .bind(lambda _: assigned(members.layers.struct(target), {("locked",): membership.locked or members.layers.struct(layer).locked}))
            .map(lambda _: target.name)
        )

    return catch(source.view_layers.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, source, member=name)).bind(filled)


def transferred_scene(members: Members, rollback: ExitStack, source: bpy.types.Scene, selected: bpy.types.ViewLayer, /) -> Outcome[str]:
    """Create a scene for one layer, preserving its render and lock settings."""

    def retained_copy(scene: bpy.types.Scene) -> Outcome[str]:
        return (
            accumulated(removed((scene, layer)) for layer in tuple(scene.view_layers) if layer.name != selected.name)
            .bind(lambda _: assigned(members.scenes.struct(scene), {("locked",): members.layers.struct(selected).locked, ("rendered",): selected.use}))
            .map(lambda _: scene.name)
        )

    return added(members, source, selected.name, Some(rollback)).bind(retained_copy)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Converting", "render_set_convert", "transferred_layer", "transferred_scene"]
