"""Captures an effect's entering image for compositor previews."""

from contextlib import ExitStack
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression import NOTHING
from expression.collections import seq
import OpenImageIO
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.entries import COLOR_INPUT
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import assigned
from rasm.datablocks.snapshots.restoration import temporary
from rasm.nodes.graphs.topology import INPUTS, member_paths
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import created
from rasm.nodes.trees.links import linked_sockets
from rasm.nodes.trees.ownership import OwnedNodes
from rasm.rasters.color.processors import color_space
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Outcome
from rasm.render_outputs.files.nodes import FileItem, FileItems
from rasm.render_sessions.capture.files import exr_format, file_output
from rasm.render_sessions.staging.graph import StagedScene

# --- [OPERATIONS] -----------------------------------------------------------------------


def captured_input(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, space: str) -> Outcome[ImageFile]:
    """Renders the entry input of the original group through isolated groups into an owned EXR in its captured encoding."""
    with ExitStack() as selected, TemporaryDirectory(dir=bpy.app.tempdir) as directory, bpy.context.temp_override(scene=scene):
        entries = tuple(scene.compositor_effects)
        selected_at = entries.index(entry)
        seq.iter(lambda pair: temporary(selected, pair[1], enable_for_render=pair[1].enable_for_preview if pair[0] < selected_at else pair[1] == entry))(enumerate(entries))
        staging = StagedScene(identity, scene)
        path = Path(directory, "entering.exr")

        def captured_tree(tree: bpy.types.NodeTree, linear: PyOpenColorIO.ColorSpace) -> Outcome[None]:
            def output(tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, target: bpy.types.Node) -> Outcome[None]:
                return (
                    FileItems(items={path.stem: FileItem(name=path.stem, socket_type="RGBA")})
                    .apply(target, identity.manifest.id, NOTHING, selected)
                    .bind(lambda _: assigned(target, member_paths(file_output(path.parent, "", exr_format(linear.getName())))))
                    .bind(lambda _: socket_at(target.inputs, 0))
                    .bind(lambda inlet: linked_sockets(tree, socket, inlet))
                    .map(lambda _: None)
                )

            return (
                OwnedNodes
                .of(tree, identity.manifest.id)
                .socket(INPUTS, COLOR_INPUT.key, output=True)
                .bind(lambda socket: created(tree, bpy.types.CompositorNodeOutputFile).bind(partial(output, tree, socket)))
            )

        def read(_: object) -> Outcome[ImageFile]:
            image = OpenImageIO.ImageBuf(str(path))
            return pixels(image).map(lambda values: ImageFile(pixels=values, colorspace=space, header=image.spec()))

        return (
            color_space(staging.config, PyOpenColorIO.ROLE_SCENE_LINEAR)
            .bind(lambda linear: staging.isolated(selected).bind(lambda _: staging.resolved(entry, (), scope=selected)).bind(lambda found: captured_tree(found[1], linear)))
            .bind(lambda _: call_operator(bpy.ops.render.render, {}))
            .bind(read)
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
