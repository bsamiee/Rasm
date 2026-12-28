"""Native layer stack copies and graph instances used for effect preparation."""

from collections.abc import Mapping
from contextlib import ExitStack
import itertools

import bpy
from expression import Error, Ok, Option, option, Some
import msgspec

from rasm.compositing.effects.camera_inputs import CameraFrame
from rasm.compositing.effects.entries import added_entry
from rasm.compositing.effects.inputs import entered, restored
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.recipes import Valued
from rasm.compositing.effects.records import Entry, requires_preparation, StagedEffect
from rasm.compositing.render_layers.recombination import Recombined
from rasm.compositing.stacks.layers import EFFECTS, LayerStack, OWNERSHIP, RenderPass, StackLayer, TITLE
from rasm.compositing.stacks.service import LayerStackService, stacked_by
from rasm.datablocks.ids.ownership import Persistence
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.trees.editing import new_group
from rasm.nodes.trees.ownership import owned
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.geometry.frames import Raster
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------

type StageTarget = tuple[tuple[bpy.types.CompositorNodeGroup, ...], CompositorEffect, Entry[StagedEffect], Mapping[tuple[bpy.types.CompositorNodeGroup, ...], tuple[Identifier, ...]]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def preview_stack(
    stacking: LayerStackService, scope: ExitStack, source: bpy.types.Scene, target: bpy.types.Scene, preset: Valued[LayerStack], rasters: Option[tuple[Raster, Raster]], /, *, lead: bool
) -> Outcome[None]:
    """Stages an image-driven copy of the full layer stack before the target's effects and scopes its data-blocks."""
    record = preset.structure
    missing = tuple(layer.name for layer in record.layers if isinstance(layer.source, RenderPass | Recombined))

    def frame(native: CameraFrame) -> CameraFrame:
        def framed(raster: tuple[Raster, Raster]) -> CameraFrame:
            data, camera = raster
            height, width = data.shape
            bounds = data.bounds
            camera_span = camera.bounds.right - camera.bounds.left
            data_span = bounds.right - bounds.left
            return msgspec.structs.replace(native, aspect=(data_span / width) / ((bounds.top - bounds.bottom) / height), scale=camera_span / data_span)

        return rasters.map(framed).default_value(native)

    def placed(tree: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[None]:
        return (
            stacking
            .written(tree, record)
            .bind(lambda _: stacking.graph(target, record, tree, files=False, scope=Some(rollback)))
            .bind(lambda desired: reconcile_tree(desired, tree, stacking.identity.manifest.id, scope=Some(rollback)))
            .bind(lambda _: added_entry(rollback, target, tree, at=Some(int(lead))))
            .bind(
                lambda entry: (
                    preset
                    .rebased("")
                    .map(lambda values: restored(stacking.identity, entry, values))
                    .default_value(Ok(False))
                    .bind(lambda _: CameraFrame.of(stacking.identity, source).map(frame).bind(lambda values: entered(stacking.identity, entry, values.values)))
                )
            )
            .map(lambda _: None)
        )

    if missing:
        return Error(Fault.of(Reason.ABSENT, source, member=f"preview render passes for {', '.join(missing)}"))
    with ExitStack() as rollback:
        return commit(
            msgspec.structs
            .replace(OWNERSHIP, saved=Persistence.RUNTIME)
            .acquire(stacking.identity.manifest.id, lambda: new_group(bpy.types.CompositorNodeTree, TITLE), source=Some(target), scope=Some(rollback))
            .bind(lambda tree: placed(tree, rollback)),
            rollback,
            Some(scope),
        )


def stack_stages(stacking: LayerStackService, tree: bpy.types.NodeTree) -> Outcome[tuple[StageTarget, ...]]:
    """Reads CPU targets in layer and effect execution order, retaining each native group instance path."""
    groups = {key: node for key, node in owned(tree, stacking.identity.manifest.id).items() if isinstance(node, bpy.types.CompositorNodeGroup)}

    def targets(layer: StackLayer) -> Outcome[tuple[StageTarget, ...]]:
        source = option.of_optional(groups.get(layer.node)).bind(lambda node: stacked_by(stacking.identity, node.node_tree).map(lambda inner: (node, inner)))
        nested = source.map(
            lambda held: stack_stages(stacking, held[1]).map(
                lambda found: tuple[StageTarget, ...](((held[0], *path), row, entry, {(held[0], *owner): keys for owner, keys in gates.items()}) for path, row, entry, gates in found)
            )
        ).default_value(Ok(()))
        entries = accumulated(stacking.rows.offering(type(entry.record)).map(lambda row: (prefix, row, entry)) for prefix, entry in zip(layer.places, layer.effects)).map(
            lambda found: tuple[StageTarget, ...](
                ((groups[prefix],), row, entry, {(): (item_key(layer.key, EFFECTS), prefix)})
                for prefix, row, entry in sorted(found, key=lambda held: stacking.rows.rank(held[1]))
                if requires_preparation(entry)
            )
        )
        return combined(nested, entries).map(lambda nested_targets, entry_targets: (*nested_targets, *entry_targets))

    return stacking.read(tree).bind(lambda record: accumulated(map(targets, record.layers))).map(lambda layers: tuple(itertools.chain.from_iterable(layers)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StageTarget", "preview_stack", "stack_stages"]
