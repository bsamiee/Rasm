"""View layer selection, render use, and preset application."""

from collections.abc import Callable

import bpy
from expression import Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.commands.results import Answer, tallied, Unchanged
from rasm.addons.settings.presets import Preset
from rasm.datablocks.rna.structs import context_member, owning_id
from rasm.editors.layout.presets import Listing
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
) -> Outcome[Answer]:
    """Applies value to each layer whose capture differs, `Unchanged` for `reason` when every layer holds it."""

    def wrote(current: tuple[T, ...]) -> Outcome[Answer]:
        differing = tuple(layer for layer, held in zip(layers, current) if not same(held, value))
        return tallied(tuple(applied(value, layer) for layer in differing)) if differing else Ok(Unchanged(reason=reason))

    return accumulated(map(captured, layers)).bind(wrote)


def layer_listing[T: msgspec.Struct](
    preset: Preset[T], captured: Callable[[bpy.types.ViewLayer], Outcome[T]], same: Callable[[T, T], bool], applied: Callable[[T, bpy.types.ViewLayer], Outcome[object]]
) -> Listing[T]:
    """Preset listing over the context layer's capture, a preset applied to every used layer of the context scene whose capture differs."""

    def current(context: bpy.types.Context) -> Outcome[T]:
        return context_member(context, bpy.types.ViewLayer).bind(captured)

    return Listing(
        preset=preset,
        current=current,
        matches=lambda context, values: current(context).map(lambda held: tuple(same(held, value) for value in values)),
        applied=lambda context, value: context_member(context, bpy.types.Scene).bind(
            lambda scene: spread(value, used(scene), captured, same, applied, f"Used view layers of {scene.name} match preset")
        ),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assign_use", "layer_listing", "layer_of", "solo_uses", "soloed", "spread", "used"]
