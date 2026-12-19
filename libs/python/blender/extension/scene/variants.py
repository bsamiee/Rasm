"""Scoped scene evaluation with Blender's native dynamic override rules."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial

import bpy
from expression import Error, option
from expression.extra.result import catch

from rasm.records.faults import accumulated, Fault, Outcome, Reason, typed

from ..data.ids.evaluation import evaluated_depsgraph
from ..data.ids.ownership import copied_block, tracked
from ..data.rna.descriptors import Value, written
from ..data.rna.paths import rna, RnaPath, Struct
from ..errors import HostReason

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def overridden(layer: bpy.types.ViewLayer, values: Mapping[bpy.types.ID, Mapping[RnaPath, Value | Struct]], /) -> Generator[Outcome[bpy.types.Depsgraph]]:
    """Layers temporary rules over the active override and yields a graph valid within this scope."""
    with ExitStack() as lifetime:
        scene = layer.id_data
        match scene, any(values.values()):
            case bpy.types.Scene() as scene, True:
                prior = scene.dynamic_override
                created = catch(bpy.data.dynamic_overrides.new, exception=RuntimeError)
                made = (
                    copied_block(prior)
                    if prior is not None
                    else created(scene.name)
                    .map_error(partial(Fault.of, HostReason.REFUSED, scene))
                    .bind(lambda made: option.of_optional(made).to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member="dynamic_override")))
                )
                assigned = (
                    tracked(lifetime, bpy.data.dynamic_overrides.remove, made)
                    .bind(lambda variant: accumulated(_configured(variant, target, members) for target, members in values.items() if members).map(lambda _: variant))
                    .bind(lambda variant: written(scene, ("dynamic_override",), variant))
                    .map(lambda _: lifetime.callback(setattr, scene, "dynamic_override", prior))
                )
                result = assigned.bind(lambda _: evaluated_depsgraph(layer))
                if result.is_error():
                    lifetime.close()
                yield result
            case _, _:
                yield evaluated_depsgraph(layer)


def _configured(variant: bpy.types.DynamicOverride, target: bpy.types.ID, members: Mapping[RnaPath, Value | Struct], /) -> Outcome[tuple[None, ...]]:
    def assigned(rule: bpy.types.DynamicOverrideRuleIDData, path: str, value: Value | Struct, /) -> Outcome[None]:
        prop = next((prop for prop in rule.properties if prop.rna_path == path), None) or rule.properties.add_for_rnapath(path)
        storage = rule.override_values
        match prop, storage:
            case bpy.types.DynamicOverrideRuleProperty(is_rnapath_invalid=False) as member, owner if owner is not None:
                return written(owner, (member.property_identifier,), value).map(lambda _: setattr(member, "is_muted", False))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, target, member=path))

    try:
        rule = variant.rules.ensure_for_iddata(target)
        if rule is not None and rule.is_muted:
            variant.rules.remove(rule)
            rule = variant.rules.ensure_for_iddata(target)
        return typed(bpy.types.DynamicOverrideRuleIDData, target, rule).bind(lambda held: accumulated(assigned(held, rna(path), value) for path, value in members.items()))
    except RuntimeError as error:
        return Error(Fault.of(HostReason.REFUSED, target, error))
