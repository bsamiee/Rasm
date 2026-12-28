"""Prepared compositor inputs and their native image lifetime."""

from collections.abc import Mapping
from functools import partial
from pathlib import Path

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
from rasm.image_data.sources.files import acquired
from rasm.image_data.sources.tags import Tag

from rasm.compositing.effects.entries import COLOR_RESULT
from rasm.compositing.effects.inputs import captured, restored
from rasm.compositing.effects.records import Prepared, Stage
from rasm.compositing.operations.masks import relayed
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, written
from rasm.nodes.expressions.placement import group_input, place_group
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.trees.editing import group_set
from rasm.nodes.trees.reconciliation import install_group
from rasm.nodes.trees.traversal import nested
from rasm.rasters.color.processors import color_space
from rasm.rasters.files.buffers import checked, pixels
from rasm.rasters.files.images import emitted, Subimage
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.rasters.geometry.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Estimate, Precision
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.render_sessions.staging.graph import Authored, Owner, Preparation, StagedScene

# --- [TYPES] ----------------------------------------------------------------------------


class PreparedStages:
    """Prepares each view and retains images until the native frame finishes."""

    __slots__ = ("images", "precision", "rasters", "staging")

    def __init__(self, staging: StagedScene, precision: Precision, rasters: Option[tuple[Raster, Raster]]) -> None:
        """Keep the input rasters and preparation state for this scene."""
        self.staging, self.precision, self.rasters = staging, precision, rasters
        self.images: dict[SceneFrame, list[bpy.types.Image]] = {}

    def image(self, path: Path, buffers: tuple[tuple[str, OpenImageIO.ImageBuf], ...]) -> Outcome[bpy.types.Image]:
        """Writes prepared pixels as one EXR part per view and loads them as one premultiplied data image, multiview across views."""
        views = tuple(name for name, _ in buffers)
        headed = len(views) > 1

        def parts(_output: OpenImageIO.ImageOutput) -> tuple[Subimage, ...]:
            return tuple(
                Subimage(
                    spec=buffer.spec(),
                    attributes=(("view", OpenImageIO.TypeString, name), ("multiView", OpenImageIO.TypeDesc(f"string[{len(views)}]"), views)) if headed else (),
                    pixels=partial(pixels, buffer),
                )
                for name, buffer in buffers
            )

        def recorded(live: bpy.types.Image) -> bpy.types.Image:
            self.images.setdefault(SceneFrame.of(self.staging.scene), []).append(live)
            return live

        def tagged(live: bpy.types.Image) -> Outcome[bpy.types.Image]:
            return (assigned(live, {("use_multiview",): True, ("views_format",): "INDIVIDUAL"}) if headed else Ok(None)).map(lambda _: live)

        def loaded(held: Path, space: PyOpenColorIO.ColorSpace) -> Outcome[bpy.types.Image]:
            return acquired(str(held), Tag(space=Some(space.getName()), alpha=Some("PREMUL")), tagged, scope=Some(self.staging.scope))

        return color_space(self.staging.config, PyOpenColorIO.ROLE_DATA).bind(lambda space: emitted(path, parts).bind(lambda held: loaded(held, space))).map(recorded)

    def stage(self, target: Preparation, path: Path, camera: Raster) -> Outcome[Authored]:
        """Runs the entry's CPU step per view over the captured pixels, its evaluated input values, and its camera frame."""
        entry, (nodes, _, record, _) = target
        key = content_hash(Stage, entry.name, tuple(node.name for node in nodes)).hex()
        prepared_path = path.with_stem(f"{path.stem}_{key}_prepared")

        def views(evaluated: bpy.types.Scene, owners: tuple[Owner, ...], values: Mapping[Identifier, Value], file: Multilayer, geometry: Multilayer) -> Outcome[Authored]:
            by_view = {geometry.parts[layer.part].get_string_attribute("view"): layer for layer in geometry.layers if layer.name == "bounds"}

            def view(layer: Layer) -> Outcome[tuple[str, Option[Prepared], tuple[Raster, Raster]]]:
                spec = file.parts[layer.part]
                name = spec.get_string_attribute("view")

                def prepared(image: OpenImageIO.ImageBuf, bounds: NDArray[numpy.float32]) -> Outcome[tuple[str, Option[Prepared], tuple[Raster, Raster]]]:
                    left, bottom, right, top = bounds[0, 0]
                    region = Rectangle(left=float(left), bottom=float(bottom), right=float(right), top=float(top))

                    def projected(source: Rectangle) -> Rectangle:
                        factor = max(source.right - source.left, source.top - source.bottom)
                        return Rectangle(
                            left=source.left + region.left * factor, bottom=source.bottom + region.bottom * factor, right=source.left + region.right * factor, top=source.bottom + region.top * factor
                        )

                    covered = self.rasters.map(lambda pair: projected(pair[0].bounds)).default_value(region)
                    rasters = (Raster(bounds=covered, shape=(spec.height, spec.width)), camera)
                    return record.record.prepared(
                        Stage(identity=self.staging.identity, values=values, config=self.staging.config, image=image, rasters=rasters, scene=evaluated, precision=self.precision)
                    ).map(lambda held: (name, held, rasters))

                bounds = (
                    option
                    .of_optional(by_view.get(name))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, geometry.path, name, member="bounds"))
                    .bind(lambda metadata: geometry.plane(metadata, ("R", "G", "B", "A")))
                )
                return combined(checked(OpenImageIO.ImageBuf(str(path), layer.part, 0)), bounds).bind(prepared)

            return accumulated(map(view, file.layers)).bind(lambda found: self.published(prepared_path, target, owners[-1], found))

        def ready(found: tuple[tuple[Owner, ...], bpy.types.NodeTree]) -> Outcome[Authored]:
            owners, tree = found
            with bpy.context.temp_override(scene=self.staging.scene):
                evaluated = self.staging.scene.evaluated_get(bpy.context.evaluated_depsgraph_get())
            return self.staging.values(owners, evaluated.compositor_effects[entry.name], tree).bind(
                lambda values: combined(Multilayer.read(path), Multilayer.read(path.with_stem(f"{path.stem}_geometry"))).bind(partial(views, evaluated, owners, values))
            )

        return self.staging.resolved(entry, nodes, scope=self.staging.scope if nodes else None).bind(ready)

    def published(self, path: Path, target: Preparation, owner: Owner, views: tuple[tuple[str, Option[Prepared], tuple[Raster, Raster]], ...]) -> Outcome[Authored]:
        """Enters measured values into the entry, or builds and assigns its job-owned group over the prepared image, answering the group and inputs each frame assigns."""
        entry, (_, row, record, _) = target

        def staged(name: str, prepared: Option[Prepared], rasters: tuple[Raster, Raster]) -> tuple[OpenImageIO.ImageBuf | None, tuple[Raster, Raster], Mapping[Identifier, Value]]:
            match prepared.to_optional():
                case OpenImageIO.ImageBuf() as image:
                    return image, rasters, {}
                case Estimate(value=OpenImageIO.ImageBuf() as image, standard_error=error):
                    self.staging.identity.telemetry.logger.debug("Staged estimate", entry=entry.name, view=name, standard_error=float(numpy.max(error, initial=0.0)))
                    return image, rasters, {}
                case (Raster() as data, Raster() as camera):
                    return None, (data, camera), {}
                case Mapping() as members:
                    return None, rasters, members
                case _:
                    return None, rasters, {}

        plan = tuple((name, *staged(name, prepared, rasters)) for name, prepared, rasters in views)
        images = tuple((name, image) for name, image, _, _ in plan if image is not None)

        def owned_tree(group: bpy.types.NodeTree) -> bpy.types.NodeTree:
            def release(tree: bpy.types.NodeTree) -> None:
                self.staging.scope.callback(bpy.data.node_groups.remove, tree)

            seq.iter(release)(tree for tree in nested((group,)) if tree.is_runtime_data)
            return group

        def grouped_tree(image: Option[bpy.types.Image]) -> Outcome[bpy.types.NodeTree]:
            def view(name: str, buffer: OpenImageIO.ImageBuf | None, rasters: tuple[Raster, Raster]) -> Outcome[NodeGroup]:
                return row.grouped(
                    self.staging.identity,
                    self.staging.scene,
                    record,
                    self.staging.config,
                    entry=Some(entry) if isinstance(owner, bpy.types.SceneCompositorEffect) else NOTHING,
                    staged=NOTHING if buffer is None else image.map(IdName.of),
                    rasters=Some(rasters),
                ).map(lambda group: msgspec.structs.replace(group, key=f"{group.key}_{name}", name=f"{group.name} {name}", single=False, saved=Persistence.RUNTIME))

            def composed(render_groups: tuple[NodeGroup, ...]) -> Outcome[bpy.types.NodeTree]:
                outputs = tuple(
                    (name, place_group(group, {**relayed(group_input, group.interface), **members}, COLOR_RESULT.key)) for (name, _, _, members), group in zip(plan, render_groups, strict=True)
                )
                result = outputs[0][1] if len(outputs) == 1 else Expr(kind=bpy.types.CompositorNodeSwitchView, inputs=outputs, socket="Image", socket_type=bpy.types.NodeSocketColor)
                return (
                    build_group(row.ownership(record).key, render_groups[0].interface, {COLOR_RESULT.key: result}, bpy.types.CompositorNodeTree, name=Some(row.title))
                    .map(lambda group: msgspec.structs.replace(group, single=False, saved=Persistence.RUNTIME))
                    .bind(lambda group: install_group(group, self.staging.identity.manifest.id, of=Some(self.staging.scene)))
                    .map(owned_tree)
                    .bind(lambda tree: row.stored(self.staging.identity, row.record).write(tree, record).map(lambda _: tree))
                )

            with bpy.context.temp_override(scene=self.staging.scene):
                return accumulated(view(name, buffer, rasters) for name, buffer, rasters, _ in plan).bind(composed)

        def placed(tree: bpy.types.NodeTree) -> Outcome[Authored]:
            wrote = (
                captured(self.staging.identity, owner).bind(lambda values: written(owner, ("node_group",), tree).bind(lambda _: restored(self.staging.identity, owner, values)).map(lambda _: None))
                if isinstance(owner, bpy.types.SceneCompositorEffect)
                else group_set(owner, tree)
            )
            return wrote.bind(lambda _: Authored.of(entry))

        return (self.image(path, images).map(Some) if images else Ok(NOTHING)).bind(grouped_tree).bind(placed)

    def freed(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Releases decoded staged buffers while keeping their EXR sources available."""
        seq.iter(lambda image: image.buffers_free())(self.images.get(SceneFrame.of(scene), ()) if scene.session_uid == self.staging.scene.session_uid else ())
        return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
