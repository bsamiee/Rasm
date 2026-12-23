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
    """Evaluates overrides over the scene's current variant for the duration of the scope."""
    scene = layer.id_data
    edits = tuple((target.original or target, members) for target, members in values.items() if members)
    if not edits or not isinstance(scene, bpy.types.Scene):
        yield evaluated_depsgraph(layer)
        return

    overrides = bpy.data.dynamic_overrides
    prior = scene.dynamic_override

    def installed(variant: bpy.types.DynamicOverride) -> Outcome[bpy.types.Depsgraph]:
        return (
            accumulated(configured(variant, target, members) for target, members in edits)
            .bind(lambda _: written(scene, ("dynamic_override",), variant))
            .map(lambda _: staging.callback(setattr, scene, "dynamic_override", prior))
            .bind(lambda _: evaluated_depsgraph(layer))
        )

    with ExitStack() as lifetime:
        with ExitStack() as staging:
            made = (
                option
                .of_optional(prior)
                .map(copied_block)
                .default_with(
                    lambda: (
                        catch(overrides.new, exception=RuntimeError)(scene.name)
                        .map_error(partial(Fault.of, HostReason.REFUSED, scene))
                        .bind(lambda block: option.of_optional(block).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member=overrides.new.__name__)))
                    )
                )
            )
            graph = retained(tracked(staging, overrides.remove, made).bind(installed), staging, Some(lifetime))
        yield graph


def configured(variant: bpy.types.DynamicOverride, target: bpy.types.ID, members: Mapping[RnaPath, Value | Struct], /) -> Outcome[tuple[None, ...]]:
    def assigned(rule: bpy.types.DynamicOverrideRuleIDData, path: str, value: Value | Struct, /) -> Outcome[None]:
        properties = rule.properties
        prop = next((member for member in properties if member.rna_path == path), None) or properties.add_for_rnapath(path)
        match prop, rule.override_values:
            case bpy.types.DynamicOverrideRuleProperty(is_rnapath_invalid=False) as member, bpy.types.DynamicOverrideRuleIDDataOverrideValues() as storage:
                return written(storage, (member.property_identifier,), value).bind(lambda _: written(member, ("is_muted",), value=False)).map(lambda _: None)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, target, member=path))

    try:
        rules = variant.rules
        rule = rules.ensure_for_iddata(target)
        if rule is not None and rule.is_muted:
            rules.remove(rule)
            rule = rules.ensure_for_iddata(target)
        return typed(bpy.types.DynamicOverrideRuleIDData, target, rule).bind(lambda held: accumulated(assigned(held, rna(path), value) for path, value in members.items()))
    except RuntimeError as error:
        return Error(Fault.of(HostReason.REFUSED, target, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["overridden"]
