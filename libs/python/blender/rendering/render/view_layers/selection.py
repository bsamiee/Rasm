"""View layer selection, render use, and preset application."""

from collections.abc import Callable
from functools import partial

import bpy
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.settings.presets import Preset
from rasm.datablocks.rna.structs import context_member, owning_id
from rasm.editors.interface.presets import PresetList
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def used(scene: bpy.types.Scene) -> tuple[bpy.types.ViewLayer, ...]:
    """Returns scene layers with `use` on, in list order."""
    return tuple(layer for layer in scene.view_layers if layer.use)


def layer_of(scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.ViewLayer]:
    """Returns the scene's view layer `name`, absent fault naming it."""
    return catch(lambda: scene.view_layers[name], exception=KeyError)().map_error(lambda cause: Fault.of(Reason.ABSENT, scene.view_layers, cause, member=name))


def solo_uses(layer: bpy.types.ViewLayer) -> tuple[tuple[bpy.types.ViewLayer, bool], ...]:
    """Returns each layer of the given layer's scene paired with the `use` rendering the given layer alone."""
    return tuple((held, held == layer) for scene in owning_id(layer, bpy.types.Scene).to_list() for held in scene.view_layers)


def assign_use(entry: tuple[bpy.types.ViewLayer, bool], /) -> None:
    """Writes the paired `use` to its layer."""
    layer, use = entry
    layer.use = use


def soloed(layer: bpy.types.ViewLayer) -> bool:
    """Turns `use` on for the given layer alone, answering whether any layer's `use` changed."""
    changed = tuple((held, use) for held, use in solo_uses(layer) if held.use != use)
    seq.iter(assign_use)(changed)
    return bool(changed)


def spread[T](
    value: T,
    layers: tuple[bpy.types.ViewLayer, ...],
    captured: Callable[[bpy.types.ViewLayer], Outcome[T]],
    same: Callable[[T, T], bool],
    applied: Callable[[T, bpy.types.ViewLayer], Outcome[object]],
    reason: str,
) -> Outcome[OperatorResult]:
    """Applies value to each layer whose capture differs, cancelled for `reason` when every layer holds it."""

    def wrote(current: tuple[T, ...]) -> Outcome[OperatorResult]:
        differing = tuple(layer for layer, held in zip(layers, current) if not same(held, value))
        return Finished.of(tuple(applied(value, layer) for layer in differing), unchanged=reason)

    return accumulated(map(captured, layers)).bind(wrote)


def layer_listing[T: msgspec.Struct](
    preset: Preset[T], captured: Callable[[bpy.types.ViewLayer], Outcome[T]], same: Callable[[T, T], bool], applied: Callable[[Addon, T, bpy.types.ViewLayer], Outcome[object]]
) -> PresetList[T]:
    """Preset listing over the context layer's capture, a preset applied to every used layer of the context scene whose capture differs."""

    def current(_addon: Addon, context: bpy.types.Context) -> Outcome[T]:
        return context_member(context, bpy.types.ViewLayer).bind(captured)

    return PresetList(
        preset=preset,
        current=current,
        apply=lambda addon, context, value: context_member(context, bpy.types.Scene).bind(
            lambda scene: spread(value, used(scene), captured, same, partial(applied, addon), f"Used view layers of {scene.name} match preset")
        ),
        matches=lambda addon, context, values: current(addon, context).map(lambda held: tuple(same(held, value) for value in values)),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assign_use", "layer_listing", "layer_of", "solo_uses", "soloed", "spread", "used"]
