"""Scoped scene evaluation with Blender's native dynamic override rules."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial

import bpy
from expression import Error, option, Some
from expression.extra.result import catch

from rasm.datablocks.errors import HostReason
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.ids.blocks import copied_block, retained, tracked
from rasm.datablocks.rna.paths import rna, RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.records.faults import accumulated, Fault, Outcome, Reason, typed

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def overridden(layer: bpy.types.ViewLayer, values: Mapping[bpy.types.ID, Mapping[RnaPath, Value | Struct]], /) -> Generator[Outcome[bpy.types.Depsgraph]]:
    """Layers temporary rules over the active override and yields a graph valid within this scope."""
    with ExitStack() as lifetime:
        scene = layer.id_data
        edits = tuple((target.original or target, members) for target, members in values.items() if members)
        if not edits or not isinstance(scene, bpy.types.Scene):
            yield evaluated_depsgraph(layer)
            return

        prior = scene.dynamic_override

        created = bpy.data.dynamic_overrides.new
        made = (
            copied_block(prior)
            if prior is not None
            else catch(created, exception=RuntimeError)(scene.name)
            .map_error(partial(Fault.of, HostReason.REFUSED, scene))
            .bind(lambda made: option.of_optional(made).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member=created.__name__)))
        )
        with ExitStack() as rollback:

            def installed(variant: bpy.types.DynamicOverride) -> Outcome[bpy.types.Depsgraph]:
                return (
                    accumulated(_configured(variant, target, members) for target, members in edits)
                    .bind(lambda _: written(scene, ("dynamic_override",), variant))
                    .map(lambda _: rollback.callback(setattr, scene, "dynamic_override", prior))
                    .bind(lambda _: evaluated_depsgraph(layer))
                )

            graph = retained(tracked(rollback, bpy.data.dynamic_overrides.remove, made).bind(installed), rollback, Some(lifetime))
        yield graph


def _configured(variant: bpy.types.DynamicOverride, target: bpy.types.ID, members: Mapping[RnaPath, Value | Struct], /) -> Outcome[tuple[None, ...]]:
    def assigned(rule: bpy.types.DynamicOverrideRuleIDData, path: str, value: Value | Struct, /) -> Outcome[None]:
        prop = rule.properties.get(path) or rule.properties.add_for_rnapath(path)
        match prop, rule.override_values:
            case bpy.types.DynamicOverrideRuleProperty(is_rnapath_invalid=False) as member, bpy.types.DynamicOverrideRuleIDDataOverrideValues() as storage:
                return written(storage, (member.property_identifier,), value).bind(lambda _: written(member, ("is_muted",), value=False)).map(lambda _: None)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, target, member=path))

    try:
        rules = variant.rules
        match rules.ensure_for_iddata(target):
            case bpy.types.DynamicOverrideRule(is_muted=True) as muted:
                rules.remove(muted)
                rule = rules.ensure_for_iddata(target)
            case current:
                rule = current
        return typed(bpy.types.DynamicOverrideRuleIDData, target, rule).bind(lambda held: accumulated(assigned(held, rna(path), value) for path, value in members.items()))
    except RuntimeError as error:
        return Error(Fault.of(HostReason.REFUSED, target, error))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["overridden"]
