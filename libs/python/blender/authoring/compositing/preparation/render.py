"""A render whose effects first need pictures of the frames below them, prepared view by view and kept until the frame is done."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord, needs_preparation, Prepared, Stage, StagedEffect
from rasm.compositing.effects.entries import EXECUTING, PlacedEffect
from rasm.compositing.effects.graphs import CameraFrame, effect_group, GroupContext
from rasm.compositing.preparation.graph import Authored, Owner, Preparation, StagedScene
from rasm.compositing.preparation.stacks import stack_stages
from rasm.compositing.stacks.store import PlacedStack, SceneStacks
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import OwnershipTag, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.editing import set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.traversal import nested
from rasm.rasters.color.processors import color_space
from rasm.rasters.files.buffers import checked, pixels
from rasm.rasters.files.images import emitted, Subimage
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.rasters.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Estimate, Precision
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.render.capture.results import RENDERS
from rasm.render.capture.stored_passes import StoredPasses
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT, effect_curves
from rasm.render.execution.render import FrameFinished, render_scope, RenderCall, rendered_as
from rasm.render.execution.renderers import NativeRenderer
from rasm.render.execution.replay import engined, PassSource, replaying, ScenePasses
from rasm.render.files.written import Written
from rasm.render.resolution.overscan import render_rasters, stated_rasters

# --- [TYPES] ----------------------------------------------------------------------------


class _StagedJob:
    """Prepares the images of each frame from its passes, then renders the frame from the same passes."""

    __slots__ = ("inputs", "passes", "prepared", "staging")

    def __init__(self, addon: Addon, scene: bpy.types.Scene, precision: Precision, rasters: tuple[Raster, Raster] | None) -> None:
        """Collect the scene, precision and any grids it states for a staged render."""
        self.staging = StagedScene(addon, scene)
        self.inputs = PreparedStages(self.staging, precision, option.of_optional(rasters))
        self.passes: dict[tuple[int, int], ScenePasses] = {}
        self.prepared: dict[int, tuple[Authored, ...]] = {}

    @staticmethod
    def restored(groups: tuple[Authored, ...]) -> Outcome[None]:
        """Assigns entry groups and inputs."""
        return accumulated(held.assigned() for held in groups).map(lambda _: None)

    def held_passes(self, source: bpy.types.Scene, frame: int) -> Outcome[ScenePasses]:
        """Returns the passes already read for a frame."""
        return option.of_optional(self.passes.get((frame, source.session_uid))).to_result_with(lambda: Fault.of(Reason.ABSENT, source, frame, member="finished passes"))

    def selected(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Assigns the current frame's prepared groups and inputs from `frame_change_pre` only while `use_lock_interface` protects main-thread state."""
        match scene.session_uid == self.staging.scene.session_uid, self.prepared.get(scene.frame_current, ()), scene.render.use_lock_interface:
            case True, (first, *rest), True:
                return self.restored((first, *rest))
            case True, (first, *_), False:
                return Error(Fault.of(Reason.UNMET, scene, first.entry.name, member="use_lock_interface"))
            case _:
                return Ok(None)

    def frame(self, directory: Path, sample: SceneFrame, passes: PassSource, original: tuple[Authored, ...], staged: tuple[Preparation, ...], /) -> Outcome[None]:
        """Reads the passes of a frame under the authored groups and engines, then prepares each staged entry from the picture that enters it."""
        scene, addon, path = self.staging.scene, self.staging.addon, directory / f"{sample.frame}_entering.exr"

        def read(source: bpy.types.Scene) -> Outcome[None]:
            return passes(source, sample.frame).map(lambda found: self.passes.update({(sample.frame, source.session_uid): found}))

        def selected(targets: tuple[Preparation, ...]) -> Outcome[None]:
            if not targets:
                self.prepared[sample.frame] = original
                return Ok(None)

            def prepare(camera: CameraFrame, rasters: tuple[Raster, Raster]) -> Outcome[None]:
                prepared = {held.entry: held for held in original}

                def staged_entry(target: Preparation) -> Outcome[None]:
                    return self.staging.prefix(target, path, camera).bind(lambda _: self.inputs.stage(target, path, rasters[1])).map(lambda held: prepared.update({held.entry: held}))

                with replaying(f"{addon.manifest.id}_prefix", lambda source, layer: self.held_passes(source, sample.frame).map(lambda found: found.get(layer))) as engine:
                    entered = engine.bind(lambda name: engined(self.staging.sources, name, lambda: completed(map(staged_entry, targets))))
                return entered.map(lambda _: self.prepared.update({sample.frame: tuple(prepared.values())}))

            return combined(CameraFrame.of(scene, addon.manifest.id), render_rasters(scene, addon.manifest.id)).bind(prepare)

        return (
            self
            .restored(original)
            .map(lambda _: seq.iter(sample.apply)(self.staging.sources))
            .bind(lambda _: completed(map(read, self.staging.sources)))
            .bind(lambda _: self.staging.active(staged))
            .bind(selected)
        )

    def rendered(self, call: RenderCall, staged: tuple[Preparation, ...], finished: FrameFinished | None, /) -> Outcome[tuple[Written, ...]]:
        """Prepares and renders one frame after another, or every frame of a movie before its render."""
        scene, addon = self.staging.scene, self.staging.addon
        replayed = msgspec.structs.replace(call, passes=self.held_passes)

        def prepared(spans: tuple[range | None, ...], authored: tuple[Authored, ...]) -> Outcome[tuple[Written, ...]]:
            with self.staging.held() as scope, ExitStack() as rollback:
                sized = accumulated(rendered_as(scope, source, scene) for source in self.staging.sources)
                rollback.callback(addon.log.logging_faults(self.restored), authored)
                hooks = ((bpy.app.handlers.frame_change_pre, self.selected), (bpy.app.handlers.render_post, self.inputs.freed))
                attached = accumulated(rollback.enter_context(Handler(handlers, body).held(addon)) for handlers, body in hooks)

                def run(span: range | None) -> Outcome[tuple[Written, ...]]:
                    samples = (SceneFrame.of(scene),) if span is None else tuple(map(SceneFrame, span))
                    self.passes.clear()
                    self.prepared.clear()
                    with TemporaryDirectory(dir=bpy.app.tempdir) as folder:
                        passes = call.passes or StoredPasses(folder=Path(folder, "passes")).read

                        def stage(sample: SceneFrame) -> Outcome[None]:
                            return self.frame(Path(folder), sample, passes, authored, staged).bind(lambda _: self.inputs.freed(scene))

                        def framed(_: object) -> Outcome[tuple[Written, ...]]:
                            seq.iter(samples[0].apply)(self.staging.sources)
                            return NativeRenderer().rendered(addon, scene, msgspec.structs.replace(replayed, frames=span), finished=finished)

                        return completed(map(stage, samples)).bind(framed)

                return combined(attached, sized).bind(lambda *_: completed(map(run, spans))).map(lambda groups: tuple(chain.from_iterable(groups)))

        return combined(replayed.spans(scene), accumulated(Authored.of(entry) for entry in dict.fromkeys(target[0] for target in staged))).bind(prepared)


class StagedRender(msgspec.Struct, frozen=True, kw_only=True):
    """Renders native frames with prepared compositor inputs for enabled CPU effects."""

    catalog: EffectCatalog
    precision: Precision = Precision()

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the scenes being rendered and the native result callbacks."""
        return (EXECUTING, RENDERS)

    @staticmethod
    def declarations(_addon: Addon, /) -> Declarations:
        """Acquires nothing of its own, its prerequisites holding what it reads."""
        return ()

    def prepares(self, addon: Addon, scene: bpy.types.Scene, /) -> Outcome[bool]:
        """Whether a render-enabled effect of the scene prepares its image outside the compositor."""
        return self.targets(addon, scene).map(bool)

    def targets(self, addon: Addon, scene: bpy.types.Scene, /) -> Outcome[tuple[Preparation, ...]]:
        """Finds the staged effects a render runs, nested ones included, that need their step now or could at another frame."""
        effects = SceneEffects(scene, self.catalog, addon.manifest.id)

        def direct(held: PlacedEffect) -> Outcome[tuple[Preparation, ...]]:
            if not issubclass(held.effect.record, StagedEffect):
                return Ok(())
            return combined(held.structure(), held.read()).map(
                lambda structure, now: (((held.owner, ((), held.effect, structure, {}))),) if effect_curves(scene, held.owner) or needs_preparation(now.record) else ()
            )

        def stacked(held: PlacedStack) -> Outcome[tuple[Preparation, ...]]:
            return stack_stages(held).map(lambda found: tuple((held.owner, target) for target in found))

        def found() -> Outcome[tuple[Preparation, ...]]:
            placed = accumulated((*map(direct, effects.entries()), *map(stacked, SceneStacks(effects).entries())))
            order = {owner: index for index, owner in enumerate(scene.compositor_effects) if owner.enable_for_render}
            return placed.map(lambda rows: tuple(sorted((row for part in rows for row in part if row[0] in order), key=lambda row: order[row[0]])))

        return found() if scene.render.use_compositing else Ok(())

    def rendered(self, addon: Addon, scene: bpy.types.Scene, call: RenderCall, /, *, finished: FrameFinished | None = None) -> Outcome[tuple[Written, ...]]:
        """Renders a scene through its staged entries, else natively, and returns the files it wrote."""
        delivered = RENDERS[addon].delivery(scene, layers=call.layers) if finished is None else finished
        held = msgspec.structs.replace(call, layers=None, camera=None, region=None, values=())

        def prepared(staged: tuple[Preparation, ...], rasters: tuple[Raster, Raster] | None) -> Outcome[tuple[Written, ...]]:
            job = _StagedJob(addon, scene, self.precision, rasters)
            ready = job.staging.active(staged) if staged and call.frames is None else Ok(staged)
            return ready.bind(lambda entries: job.rendered(held, entries, delivered) if entries else NativeRenderer().rendered(addon, scene, held, finished=delivered))

        with render_scope(scene, call) as ready:
            return combined(ready, self.targets(addon, scene), stated_rasters(scene, addon.manifest.id)).bind(lambda _, staged, rasters: prepared(staged, rasters))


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
            return (write(live, {"use_multiview": True, "views_format": "INDIVIDUAL"}) if headed else Ok(None)).map(lambda _: live)

        def loaded(held: Path, space: PyOpenColorIO.ColorSpace) -> Outcome[bpy.types.Image]:
            return load_image(held, ImageSettings(colorspace=space.getName(), alpha_mode="PREMUL"), use=tagged, check_existing=False, scope=self.staging.scope)

        return color_space(self.staging.config, PyOpenColorIO.ROLE_DATA).bind(lambda space: emitted(path, parts).bind(lambda held: loaded(held, space))).map(recorded)

    def stage(self, target: Preparation, path: Path, camera: Raster) -> Outcome[Authored]:
        """Runs the entry's CPU step per view over the captured pixels, its evaluated input values, and its camera frame."""
        entry, (nodes, effect, record, _) = target
        namespace = self.staging.addon.manifest.id
        trees = tuple(tree for node in nodes if isinstance(tree := node.id_data, bpy.types.NodeTree))
        keys = {node: tag.key for tree in trees for node in tree.nodes for tag in OwnershipTag.read(namespace, node).to_list()}
        key = content_hash(Stage, entry.name, tuple(node.name for node in nodes)).hex()
        prepared_path = path.with_stem(f"{path.stem}_{key}_prepared")

        def views(evaluated: bpy.types.Scene, owners: tuple[Owner, ...], values: Mapping[Identifier, Value | EditorSettings], file: Multilayer, geometry: Multilayer) -> Outcome[Authored]:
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
                    stage = Stage(
                        addon=self.staging.addon,
                        name="/".join((entry.name, *(keys[node] for node in nodes if node in keys))),
                        values=values,
                        config=self.staging.config,
                        image=image,
                        rasters=rasters,
                        scene=evaluated,
                        precision=self.precision,
                    )

                    def run(held: CompositorRecord) -> Outcome[Option[Prepared]]:
                        return held.prepare(stage) if isinstance(held, StagedEffect) else Ok(NOTHING)

                    return effect.filled(record, values).bind(lambda held: run(held.record)).map(lambda held: (name, held, rasters))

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
        entry, (_, effect, record, _) = target
        namespace = self.staging.addon.manifest.id

        def staged(name: str, prepared: Option[Prepared], rasters: tuple[Raster, Raster]) -> tuple[OpenImageIO.ImageBuf | None, tuple[Raster, Raster], Mapping[Identifier, Value]]:
            match prepared.to_optional():
                case OpenImageIO.ImageBuf() as image:
                    return image, rasters, {}
                case Estimate(value=OpenImageIO.ImageBuf() as image, standard_error=error):
                    self.staging.addon.log.logger.debug("Staged estimate", entry=entry.name, view=name, standard_error=float(numpy.max(error, initial=0.0)))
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
                shown = None if buffer is None else image.map(IdName.of).to_optional()
                context = GroupContext(scene=self.staging.scene, namespace=namespace, config=self.staging.config, rasters=rasters, image=shown)
                return effect_group(effect, record, context).map(
                    lambda group: msgspec.structs.replace(group, key=f"{group.key}_{name}", name=f"{group.name} {name}", single=False, saved=Persistence.RUNTIME)
                )

            def composed(render_groups: tuple[NodeGroup, ...]) -> Outcome[bpy.types.NodeTree]:
                outputs = tuple(
                    (name, group.node({**{socket.key: group_input(socket) for socket in group.interface.input_sockets()}, **members}, COLOR_RESULT.key))
                    for (name, _, _, members), group in zip(plan, render_groups, strict=True)
                )
                result = outputs[0][1] if len(outputs) == 1 else Expr(kind=bpy.types.CompositorNodeSwitchView, inputs=outputs, socket="Image", socket_type=bpy.types.NodeSocketColor)
                return (
                    NodeGroup
                    .of(effect.kind, render_groups[0].interface, {COLOR_RESULT.key: result}, bpy.types.CompositorNodeTree, name=effect.title)
                    .map(lambda group: msgspec.structs.replace(group, single=False, saved=Persistence.RUNTIME))
                    .bind(lambda group: group.install(self.staging.addon.manifest.id, of=Some(self.staging.scene)))
                    .map(owned_tree)
                    .bind(lambda tree: PlacedEffect.stored(namespace, effect.record).write(tree, record).map(lambda _: tree))
                )

            with bpy.context.temp_override(scene=self.staging.scene):
                return accumulated(view(name, buffer, rasters) for name, buffer, rasters, _ in plan).bind(composed)

        def placed(tree: bpy.types.NodeTree) -> Outcome[Authored]:
            wrote = (
                KeyedTree
                .used_by(owner, namespace)
                .bind(lambda keys: accumulated(keys.value(owner, key).map(lambda value, key=key: (key, value)) for key in keys.sockets.inputs if key != COLOR_INPUT.key))
                .bind(lambda held: write(owner, {"node_group": tree}).bind(lambda _: KeyedTree.of(tree, namespace).write(owner, dict(held))))
                .map(lambda _: None)
                if isinstance(owner, bpy.types.SceneCompositorEffect)
                else set_group_tree(owner, tree)
            )
            return wrote.bind(lambda _: Authored.of(entry))

        return (self.image(path, images).map(Some) if images else Ok(NOTHING)).bind(grouped_tree).bind(placed)

    def freed(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Releases decoded staged buffers while keeping their EXR sources available."""
        seq.iter(lambda image: image.buffers_free())(self.images.get(SceneFrame.of(scene), ()) if scene.session_uid == self.staging.scene.session_uid else ())
        return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StagedRender"]
