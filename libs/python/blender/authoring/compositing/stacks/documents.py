"""Layered documents of a stack, from the files it writes with each frame."""

from functools import partial

import bpy
from expression import Ok, option, try_downcast
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.effects.declaration import stated
from rasm.compositing.operations.blending import photoshop
from rasm.compositing.stacks.layers import Adjustment, COMPOSITE_PART, LayerStack, StackLayer
from rasm.compositing.stacks.store import PlacedStack
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import evaluate_frames, SceneFrame
from rasm.nodes.trees.keys import KeyedTree
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Coded, Depth, unassociated
from rasm.rasters.files.documents import Document, DocumentLayers, LayerGroup, PixelLayer
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, present
from rasm.render.paths.images import file_output_path

# --- [OPERATIONS] -----------------------------------------------------------------------


def document(stack: PlacedStack, config: PyOpenColorIO.Config, view: DisplayView, frame: Multilayer, depth: Depth) -> Outcome[Document]:
    """Reads the layers of a stack and of the stacks nested in it from the files of a saved frame, with the values they have at that frame."""
    scene = stack.scene
    number = present(
        frame.path, "Frame", option.of_optional(next(iter(frame.parts.values()), None)).bind(lambda part: option.of_optional(try_downcast(str, part.getattribute("Frame", OpenImageIO.TypeString))))
    ).bind(lambda text: catch(int, exception=ValueError)(text).map_error(partial(Fault.of, BlenderReason.REFUSED, frame.path)))

    def layered[O: bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup](held: PlacedStack[O], at: int) -> Outcome[tuple[DocumentLayers, NDArray[numpy.float32]]]:
        return combined(held.group, held.read(), held.nested()).bind(partial(filed, at, held.namespace))

    def filed(
        at: int, namespace: str, tree: bpy.types.NodeTree, record: LayerStack, nested: tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]
    ) -> Outcome[tuple[DocumentLayers, NDArray[numpy.float32]]]:
        shown = frozenset(layer.key for layer in record.composited())
        nodes = KeyedTree.of(tree, namespace).nodes
        inside: dict[bpy.types.Node | None, PlacedStack[bpy.types.CompositorNodeGroup]] = {held.owner: held for held in nested}
        writer = next((node for node in nodes.values() if isinstance(node, bpy.types.CompositorNodeOutputFile)), None)
        path = present(tree.nodes, bpy.types.CompositorNodeOutputFile, writer).bind(lambda node: file_output_path(scene, node, at, animation=None))

        def planes(file: Multilayer) -> Outcome[tuple[DocumentLayers, NDArray[numpy.float32]]]:
            layers_by_name = {layer.name: layer for layer in reversed(file.layers)}

            def raw(name: str) -> Outcome[NDArray[numpy.float32]]:
                found = present(file.path, name, layers_by_name.get(name))
                return found.bind(lambda layer: file.plane(layer, layer.channels))

            def formed(name: str) -> Outcome[NDArray[numpy.float32]]:
                return raw(name).bind(lambda pixels: view.form(config, pixels)).map(unassociated)

            def color(name: str) -> Outcome[tuple[NDArray[Coded], NDArray[Coded]]]:
                return formed(name).map(lambda pixels: (depth.coded(pixels[..., :3]), depth.coded(pixels[..., 3])))

            def each(layer: StackLayer) -> Outcome[PixelLayer | LayerGroup]:
                visible, mode, opacity = layer.key in shown, photoshop(str(layer.blend.mode)), float(stated(layer.blend.opacity))
                inner = inside.get(nodes.get(layer.node))
                if isinstance(layer.source, Adjustment):
                    return color(layer.composite_part).map(lambda codes: PixelLayer(name=layer.name, color=codes[0], alpha=codes[1], visible=visible))
                if inner is not None and layer.plain:
                    return layered(inner, at).map(lambda held: LayerGroup(name=layer.name, layers=held[0], mode=mode, opacity=opacity, visible=visible))
                mask = raw(layer.mask_part).map(lambda pixels: depth.coded(pixels[..., 0])) if layer.blend.masks or layer.matte else Ok(None)
                return combined(color(layer.key), mask).map(lambda codes, cover: PixelLayer(name=layer.name, color=codes[0], alpha=codes[1], mask=cover, mode=mode, opacity=opacity, visible=visible))

            return combined(accumulated(map(each, record.layers)), formed(COMPOSITE_PART)).outcome

        return path.bind(Multilayer.read).bind(planes)

    space = present(config, f"{view.display}/{view.view}", view.colorspace(config))

    def evaluated(at: int, graph: bpy.types.Depsgraph) -> Outcome[tuple[DocumentLayers, NDArray[numpy.float32]]]:
        return present(graph, "scene_eval", graph.scene_eval).bind(lambda held: layered(stack.at(held), at))

    layers = number.bind(lambda at: evaluate_frames(scene.view_layers[0], (SceneFrame(at),), partial(evaluated, at))).map(lambda found: found[0])
    return combined(layers, space).map(
        lambda held, found: Document(layers=held[0], composite=depth.coded(held[1]), colorspace=found.getName(), density=scene.render.ppm_factor / scene.render.ppm_base)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
