"""Scoped scene evaluation with Blender's native dynamic override rules."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial

import bpy
from expression import option
from expression.extra.result import catch

from rasm.records.faults import accumulated, Fault, Outcome, Reason, typed

from ..data.ids.evaluation import evaluated_depsgraph
from ..data.ids.ownership import tracked
from ..data.rna.descriptors import Value, written
from ..data.rna.paths import rna, RnaPath, Struct
from ..errors import HostReason

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def overridden(layer: bpy.types.ViewLayer, values: Mapping[bpy.types.ID, Mapping[RnaPath, Value | Struct]], /) -> Generator[Outcome[bpy.types.Depsgraph]]:
    """Evaluates a layer with temporary native rules and restores the scene's active set at exit."""
    with ExitStack() as lifetime:

        def attached(scene: bpy.types.Scene) -> Outcome[bpy.types.Depsgraph]:
            prior = scene.dynamic_override
            made = (
                catch(bpy.data.dynamic_overrides.new, exception=RuntimeError)(scene.name)
                .map_error(partial(Fault.of, HostReason.REFUSED, scene))
                .bind(lambda variant: option.of_optional(variant).to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member="dynamic_override")))
            )
            return (
                tracked(lifetime, bpy.data.dynamic_overrides.remove, made)
                .bind(lambda variant: accumulated(configured(variant, target, members) for target, members in values.items() if members).map(lambda _: variant))
                .bind(lambda variant: written(scene, ("dynamic_override",), variant))
                .map(lambda _: lifetime.callback(setattr, scene, "dynamic_override", prior))
                .bind(lambda _: evaluated_depsgraph(layer))
            )

        result = typed(bpy.types.Scene, layer, layer.id_data).bind(attached) if any(values.values()) else evaluated_depsgraph(layer)
        match result.is_error():
            case True:
                lifetime.close()
            case False:
                pass
        yield result


def configured(variant: bpy.types.DynamicOverride, target: bpy.types.ID, members: Mapping[RnaPath, Value | Struct], /) -> Outcome[None]:
    def added(rule: bpy.types.DynamicOverrideRuleIDData, path: str, value: Value | Struct, /) -> Outcome[None]:
        def stored(prop: bpy.types.DynamicOverrideRuleProperty) -> Outcome[None]:
            storage = rule.override_values
            return (
                option
                .of_optional(storage)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, rule, member="override_values"))
                .bind(lambda owner: written(owner, (prop.property_identifier,), value))
                .map(lambda _: None)
            )

        return (
            catch(rule.properties.add_for_rnapath, exception=RuntimeError)(path)
            .map_error(partial(Fault.of, HostReason.REFUSED, target, member=path))
            .bind(lambda prop: option.of_optional(prop).to_result_with(lambda: Fault.of(Reason.OUTSIDE, target, member=path)))
            .bind(stored)
        )

    return (
        catch(variant.rules.ensure_for_iddata, exception=RuntimeError)(target)
        .map_error(partial(Fault.of, HostReason.REFUSED, target))
        .bind(partial(typed, bpy.types.DynamicOverrideRuleIDData, target))
        .bind(lambda rule: accumulated(added(rule, rna(path), value) for path, value in members.items()))
        .map(lambda _: None)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["overridden"]
