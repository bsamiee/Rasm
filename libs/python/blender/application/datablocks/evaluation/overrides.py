"""A scene evaluated with other values than its data-blocks hold, through Blender's dynamic overrides."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial

import bpy
from expression import Ok, option
from expression.extra.result import catch

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def dynamic_overrides(view_layer: bpy.types.ViewLayer, values: Mapping[bpy.types.ID, Mapping[str, Value | BpyStruct]], /) -> Generator[Outcome[bpy.types.Depsgraph]]:
    """Yields the layer evaluated with members of data-blocks at other values, on top of the overrides the scene already uses, which come back at the end.

    The data-blocks themselves keep their values, so nothing is marked as edited and a linked one can take part.
    """
    scene = view_layer.id_data
    edits = tuple((target.original or target, members) for target, members in values.items() if members)
    if not edits or not isinstance(scene, bpy.types.Scene):
        yield evaluated_depsgraph(view_layer)
        return

    def new() -> Outcome[bpy.types.DynamicOverride]:
        return (
            catch(bpy.data.dynamic_overrides.new, exception=RuntimeError)(scene.name)
            .map_error(partial(Fault.of, BlenderReason.REFUSED, scene))
            .bind(lambda block: option.of_optional(block).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="dynamic_override")))
        )

    with ExitStack() as lifetime:
        with ExitStack() as staging:

            def evaluated(override: bpy.types.DynamicOverride) -> Outcome[bpy.types.Depsgraph]:
                return (
                    accumulated(_overridden(override, target, members) for target, members in edits)
                    .bind(lambda _: write(scene, {"dynamic_override": override}, scope=staging))
                    .bind(lambda _: evaluated_depsgraph(view_layer))
                )

            graph = commit(build_id(option.of_optional(scene.dynamic_override).map(copy_id).default_with(new), evaluated, staging), staging, lifetime)
        yield graph


def _overridden(override: bpy.types.DynamicOverride, target: bpy.types.ID, members: Mapping[str, Value | BpyStruct], /) -> Outcome[tuple[None, ...]]:
    """States the members of a data-block in an override, taking the place of a rule for it that is muted."""

    def stated(rule: bpy.types.DynamicOverrideRuleIDData, path: str, value: Value | BpyStruct, /) -> Outcome[None]:
        properties = rule.properties
        held = next((member for member in properties if member.rna_path == path), None)
        found = (Ok(held) if held is not None else bpy_call(target, properties.add_for_rnapath, path)).bind(partial(typed, bpy.types.DynamicOverrideRuleProperty, target))
        return (
            combined(
                found.filter_with(lambda member: not member.is_rnapath_invalid, lambda _: Fault.of(Reason.ABSENT, target, member=path)),
                typed(bpy.types.DynamicOverrideRuleIDDataOverrideValues, target, rule.override_values),
            )
            .bind(lambda member, storage: write(storage, {member.property_identifier: value}).bind(lambda _: write(member, {"is_muted": False})))
            .map(lambda _: None)
        )

    def rule() -> bpy.types.DynamicOverrideRule | None:
        rules = override.rules
        held = rules.ensure_for_iddata(target)
        if held is None or not held.is_muted:
            return held
        rules.remove(held)
        return rules.ensure_for_iddata(target)

    return bpy_call(target, rule).bind(partial(typed, bpy.types.DynamicOverrideRuleIDData, target)).bind(lambda held: accumulated(stated(held, path, value) for path, value in members.items()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["dynamic_overrides"]
