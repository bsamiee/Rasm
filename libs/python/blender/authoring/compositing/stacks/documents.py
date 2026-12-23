"""Layered documents reconstructed from compositor stack file outputs."""

from collections.abc import Callable
from functools import partial

import bpy
from expression import NOTHING, Ok, option, Some, try_downcast
from expression.collections import Seq
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.effects.inputs import entry_value
from rasm.compositing.operations.blending import MODE, OPACITY, photoshop
from rasm.compositing.stacks.layers import Adjustment, COMPOSITE_PART, LayerStack, StackLayer
from rasm.compositing.stacks.service import LayerStackService, nested_tree
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.keys import grouped_value
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.trees.ownership import owned
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Coded, Depth, unassociated
from rasm.rasters.files.documents import Document, DocumentLayers, LayerGroup, PixelLayer
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason, typed
from rasm.render_outputs.paths.images import file_output_path

# --- [OPERATIONS] -----------------------------------------------------------------------


def document(stacking: LayerStackService, config: PyOpenColorIO.Config, view: DisplayView, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
    """Reads a stack's composited layers and nested groups at the saved frame."""
    stack_identity = stacking.identity
    number = (
        option
        .of_optional(next(iter(frame.parts.values()), None))
        .bind(lambda part: option.of_optional(try_downcast(str, part.getattribute("Frame", OpenImageIO.TypeString))))
        .to_result_with(partial(Fault.of, Reason.ABSENT, frame.path, member="Frame"))
        .bind(lambda text: catch(int, exception=ValueError)(text).map_error(partial(Fault.of, HostReason.REFUSED, frame.path)))
    )

    def read_tree(tree: bpy.types.NodeTree, record: LayerStack, at: int, valued_reader: Callable[[Key], Outcome[Value]]) -> Outcome[tuple[DocumentLayers, NDArray[numpy.float32]]]:
        shown = frozenset(layer.key for layer, _ in record.composited())
        nodes = owned(tree, stack_identity.manifest.id)
        path = (
            Seq(nodes.values())
            .try_pick(lambda node: option.of_optional(try_downcast(bpy.types.CompositorNodeOutputFile, node)))
            .to_result_with(partial(Fault.of, Reason.ABSENT, tree.nodes, member=bpy.types.CompositorNodeOutputFile))
            .bind(lambda node: file_output_path(scene, node, at, animation=NOTHING))
        )

        def planes(file: Multilayer) -> Outcome[tuple[DocumentLayers, NDArray[numpy.float32]]]:
            layers_by_name = {layer.name: layer for layer in reversed(file.layers)}

            def raw(name: str) -> Outcome[NDArray[numpy.float32]]:
                found = option.of_optional(layers_by_name.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member=name))
                return found.bind(lambda layer: file.plane(layer, layer.channels))

            def formed(name: str) -> Outcome[NDArray[numpy.float32]]:
                return raw(name).bind(lambda pixels: view.form(config, pixels)).map(unassociated)

            def color(name: str) -> Outcome[tuple[NDArray[Coded], NDArray[Coded]]]:
                return formed(name).bind(lambda pixels: paired(depth.coded(pixels[..., :3]), depth.coded(pixels[..., 3])))

            def blend(layer: StackLayer) -> Outcome[tuple[object, float]]:
                read = partial(item_key, layer.key, StackLayer.blend)
                return paired(valued_reader(read(MODE.key)), valued_reader(read(OPACITY.key)).bind(partial(typed, float, layer.key)))

            def each(layer: StackLayer) -> Outcome[PixelLayer | LayerGroup]:
                visible = layer.key in shown

                def grouped(inner: bpy.types.NodeTree) -> Outcome[LayerGroup]:
                    return joined(
                        lambda inner_record, mode: read_tree(inner, inner_record, at, partial(grouped_value, stack_identity.manifest.id, inner, nodes[layer.node])).map(
                            lambda held: LayerGroup(name=layer.name, layers=held[0], mode=photoshop(str(mode[0])), opacity=mode[1], visible=visible)
                        ),
                        stacking.read(inner),
                        blend(layer),
                    )

                def pictured() -> Outcome[PixelLayer]:
                    mask = raw(layer.mask_part).bind(lambda pixels: depth.coded(pixels[..., 0])).map(Some) if layer.blend.masks or layer.matte else Ok(NOTHING)
                    return combined(
                        lambda alpha, mask_val, mode: PixelLayer(name=layer.name, color=alpha[0], alpha=alpha[1], mask=mask_val, mode=photoshop(str(mode[0])), opacity=mode[1], visible=visible),
                        color(layer.key),
                        mask,
                        blend(layer),
                    )

                match layer.source:
                    case Adjustment():
                        return color(layer.composite_part).map(lambda codes: PixelLayer(name=layer.name, color=codes[0], alpha=codes[1], visible=visible))
                    case _:
                        return nested_tree(stack_identity, tree, layer).filter(lambda _: layer.plain).map(grouped).default_with(pictured)

            return paired(accumulated(map(each, record.layers)), formed(COMPOSITE_PART))

        return path.bind(Multilayer.read).bind(planes)

    def composed(entry: bpy.types.SceneCompositorEffect, tree: bpy.types.NodeTree, record: LayerStack, at: int) -> Outcome[Document]:
        density = scene.render.ppm_factor / scene.render.ppm_base
        space = view.colorspace(config).to_result_with(partial(Fault.of, Reason.ABSENT, config, member=f"{view.display}/{view.view}"))
        return joined(
            lambda layered_doc, space_obj: depth.coded(layered_doc[1]).map(lambda composite: Document(layers=layered_doc[0], composite=composite, colorspace=space_obj.getName(), density=density)),
            read_tree(tree, record, at, partial(entry_value, stack_identity, entry)),
            space,
        )

    return stacking.head(scene).bind(lambda held: joined(partial(composed, held[0], held[1]), stacking.read(held[1]), number))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["document"]
