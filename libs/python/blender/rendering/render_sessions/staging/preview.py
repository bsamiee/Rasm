"""Captures an effect's entering image for compositor previews."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression.collections import seq
import OpenImageIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color.transforms import COLOR_INPUT
from rasm.datablocks.operators import called
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.snapshots.restoration import temporary
from rasm.nodes.graphs.topology import INPUTS, member_paths
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import created
from rasm.nodes.trees.links import linked_sockets
from rasm.nodes.trees.ownership import OwnedNodes
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Outcome
from rasm.render_outputs.files.nodes import FileItem, FileItems
from rasm.render_sessions.capture.passes import capture_format
from rasm.render_sessions.staging.graph import capture_members, StagedScene


def captured_input(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, original: bpy.types.NodeTree, space: str) -> Outcome[ImageFile]:
    """Renders the entry input of the original group through isolated groups into an owned EXR in its captured encoding."""
    with ExitStack() as selected, TemporaryDirectory(dir=bpy.app.tempdir) as directory, bpy.context.temp_override(scene=scene):
        entries = tuple(scene.compositor_effects)
        selected_at = entries.index(entry)
        seq.iter(lambda pair: temporary(selected, pair[1], enable_for_render=pair[1].enable_for_preview if pair[0] < selected_at else pair[1] == entry))(enumerate(entries))
        staging = StagedScene(identity, scene)
        scope = selected.enter_context(staging.held(private=True))
        path = Path(directory, "entering.exr")

        def captured_tree(copies: Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]) -> Outcome[None]:
            def output(tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, target: bpy.types.Node) -> Outcome[None]:
                return (
                    FileItems(items={path.stem: FileItem(name=path.stem, socket_type="RGBA")})
                    .write(target, identity.manifest.id)
                    .bind(lambda _: assigned(target, member_paths(capture_members(path.parent, "", capture_format(staging.config)))))
                    .bind(lambda _: socket_at(target.inputs, 0))
                    .bind(lambda inlet: linked_sockets(tree, socket, inlet))
                    .map(lambda _: None)
                )

            tree = copies[original]
            return (
                OwnedNodes
                .of(tree, identity.manifest.id)
                .socket(INPUTS, COLOR_INPUT.key, output=True)
                .bind(lambda socket: created(tree, bpy.types.CompositorNodeOutputFile).bind(partial(output, tree, socket)))
            )

        def read(_: object) -> Outcome[ImageFile]:
            image = OpenImageIO.ImageBuf(str(path))
            return pixels(image).map(lambda values: ImageFile(pixels=values, colorspace=space, header=image.spec()))

        return staging.copied(scope, isolated=True).bind(captured_tree).bind(lambda _: called(bpy.ops.render.render, {})).bind(read)


__all__ = ["captured_input"]
