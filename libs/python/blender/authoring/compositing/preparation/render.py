"""A render whose effects first need pictures of the frames below them, prepared view by view and kept until the frame is done."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import needs_preparation, Prepared, Stage, StagedEffect, Stateful
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.effects.graphs import CameraFrame, effect_group, GroupContext
from rasm.compositing.preparation.graph import Authored, evaluated_scene, Owner, Preparation, stack_stages, StagedScene
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.animation import animated_paths
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import OwnershipTag, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.trees.editing import set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import nested
from rasm.rasters.color.processors import color_space
from rasm.rasters.files.buffers import checked, pixels
from rasm.rasters.files.images import emitted, Subimage
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.rasters.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Estimate, Precision
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, present, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.progress import continued, each, within
from rasm.records.transactions import unwrap
from rasm.render.capture.stored_passes import StoredPasses
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT, Enabled
from rasm.render.execution.render import FrameFinished, render_context, render_handlers, render_overrides, render_steps, RenderCall, RenderSteps, run_render_steps
from rasm.render.execution.replay import PassSource, replaying, ScenePasses
from rasm.render.files.written import Written
from rasm.render.resolution.framing import render_rasters, stated_rasters

# --- [TYPES] ----------------------------------------------------------------------------


class _StagedJob:
    """Prepares the images of each frame from its passes, then renders the frame from the same passes."""

    __slots__ = ("inputs", "passes", "prepared", "staging", "targets")

    def __init__(
        self, scene: bpy.types.Scene, namespace: str, precision: Precision, rasters: tuple[Raster, Raster] | None, targets: Callable[[bpy.types.Scene], Outcome[tuple[Preparation, ...]]]
    ) -> None:
        """Collect the scene, precision and any grids it states for a staged render, and what finds the effects a frame prepares."""
        self.targets = targets
        self.staging = StagedScene(scene, namespace)
        self.inputs = PreparedStages(self.staging, precision, rasters)
        self.passes: dict[tuple[int, int], ScenePasses] = {}
        self.prepared: dict[int, tuple[Authored, ...]] = {}

    @staticmethod
    def restored(groups: tuple[Authored, ...]) -> Outcome[None]:
        """Assigns entry groups and inputs."""
        return accumulated(held.assigned() for held in groups).map(lambda _: None)

    def held_passes(self, source: bpy.types.Scene, frame: int) -> Outcome[ScenePasses]:
        """Returns the passes already read for a frame."""
        return present(source, f"finished passes of frame {frame}", self.passes.get((frame, source.session_uid)))

    def selected(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Assigns the current frame's prepared groups and inputs from `frame_change_pre` only while `use_lock_interface` protects main-thread state."""
        match scene.session_uid == self.staging.scene.session_uid, self.prepared.get(scene.frame_current, ()), scene.render.use_lock_interface:
            case True, (first, *rest), True:
                return self.restored((first, *rest))
            case True, (first, *_), False:
                return Error(Fault.of(Reason.UNMET, scene, first.entry.name, member="use_lock_interface"))
            case _:
                return Ok(None)

    def frame(self, directory: Path, sample: SceneFrame, passes: PassSource | StoredPasses, original: tuple[Authored, ...], /) -> RenderSteps[None]:
        """Reads the passes of a frame under the authored groups and engines, then prepares each staged entry from the picture that enters it."""
        scene, namespace, path = self.staging.scene, self.staging.namespace, directory / f"{sample.frame}_entering.exr"

        def read(source: bpy.types.Scene) -> RenderSteps[None]:
            found = (yield from passes.steps(source, sample.frame)) if isinstance(passes, StoredPasses) else passes(source, sample.frame)
            return found.map(lambda held: self.passes.update({(sample.frame, source.session_uid): held}))

        def selected(targets: tuple[Preparation, ...]) -> Outcome[None]:
            if not targets:
                self.prepared[sample.frame] = original
                return Ok(None)

            def prepare(camera: CameraFrame, rasters: tuple[Raster, Raster]) -> Outcome[None]:
                prepared = {held.entry: held for held in original}

                def staged_entry(target: Preparation) -> Outcome[None]:
                    return self.staging.prefix(target, path, camera).bind(partial(self.inputs.stage, target, path, rasters[1])).map(lambda held: prepared.update({held.entry: held}))

                with replaying(f"{namespace}_prefix", self.staging.sources, lambda source, layer: self.held_passes(source, sample.frame).map(lambda found: found.get(layer))) as entered:
                    return entered.bind(lambda _: completed(map(staged_entry, targets))).map(lambda _: self.prepared.update({sample.frame: tuple(prepared.values())}))

            return combined(CameraFrame.of(scene, namespace), render_rasters(scene, namespace)).bind(prepare)

        ready = self.restored(original).map(lambda _: seq.iter(sample.apply)(self.staging.sources))
        held = yield from continued(ready, lambda _: each(self.staging.sources, read))
        return held.bind(lambda _: self.targets(evaluated_scene(scene))).bind(selected)

    def rendered(self, call: RenderCall, staged: tuple[Preparation, ...], finished: FrameFinished | None, /) -> RenderSteps[tuple[Written, ...]]:
        """Prepares and renders one frame after another, or every frame of a movie before its render."""
        scene, namespace = self.staging.scene, self.staging.namespace
        replayed = msgspec.structs.replace(call, passes=self.held_passes)

        def prepared(spans: tuple[range | None, ...], authored: tuple[Authored, ...]) -> RenderSteps[tuple[Written, ...]]:
            hooks = ((bpy.app.handlers.frame_change_pre, self.selected), (bpy.app.handlers.render_post, self.inputs.freed))
            with self.staging.held(), ExitStack() as rollback, render_handlers(scene, *hooks) as faults:
                rollback.callback(lambda: unwrap(self.restored(authored)))

                def run(span: range | None) -> RenderSteps[tuple[Written, ...]]:
                    samples = (SceneFrame.of(scene),) if span is None else tuple(map(SceneFrame, span))
                    self.passes.clear()
                    self.prepared.clear()
                    with TemporaryDirectory(dir=bpy.app.tempdir) as folder:
                        passes = call.passes or StoredPasses(folder=Path(folder, "passes"))

                        def stage(sample: SceneFrame) -> RenderSteps[None]:
                            made = yield from self.frame(Path(folder), sample, passes, authored)
                            return made.bind(lambda _: self.inputs.freed(scene))

                        def framed(_: object) -> RenderSteps[tuple[Written, ...]]:
                            seq.iter(samples[0].apply)(self.staging.sources)
                            return render_steps(scene, msgspec.structs.replace(replayed, frames=span), namespace=namespace, finished=finished)

                        return (yield from continued((yield from each(samples, stage)), framed))

                files = (yield from each(spans, run)).map(lambda groups: tuple(chain.from_iterable(groups)))
                return files.bind(lambda wrote: Error((faults[0], *faults[1:])) if faults else Ok(wrote))

        entries = accumulated(Authored.of(entry) for entry in dict.fromkeys(target.entry for target in staged))
        return (yield from continued(combined(replayed.spans(scene), entries).outcome, lambda held: prepared(*held)))


class StagedRender(msgspec.Struct, frozen=True, kw_only=True):
    """Renders as `render` does, after effects of a catalog have prepared the images they compute outside the compositor, frame by frame."""

    catalog: EffectCatalog
    precision: Precision = Precision()

    def prepares(self, scene: bpy.types.Scene, /, *, namespace: str) -> Outcome[bool]:
        """Whether an effect the scene renders with prepares its image outside the compositor."""
        return self._targets(scene, namespace).map(bool)

    def _targets(self, scene: bpy.types.Scene, namespace: str, evaluated: bpy.types.Scene | None = None, /) -> Outcome[tuple[Preparation, ...]]:
        """Finds the effects to prepare, nested ones included: what runs in an evaluated copy of the scene, or without one all that could at some frame."""
        effects = SceneEffects(scene, self.catalog, namespace)

        def direct(held: PlacedEffect, owner: bpy.types.SceneCompositorEffect, paths: tuple[str, ...]) -> Outcome[tuple[Preparation, ...]]:
            now = held.read() if evaluated is None else held.at(evaluated).read()
            return now.map(lambda entry: (Preparation(entry=owner, effect=held.effect, record=entry),) if paths or needs_preparation(entry.record) else ())

        placed = {held.owner: held for held in effects.entries() if issubclass(held.effect.record, StagedEffect)}
        stacks = {held.owner: held for held in SceneStacks(effects).entries()}

        def found(owner: bpy.types.SceneCompositorEffect, paths: tuple[str, ...]) -> Outcome[tuple[Preparation, ...]]:
            flagged = owner if evaluated is None else evaluated.compositor_effects[owner.name]
            if not flagged.enable_for_render and Enabled.RENDER not in paths:
                return Ok(())
            return stack_stages(stacks[owner], owner, evaluated) if owner in stacks else direct(placed[owner], owner, paths)

        def animated(owner: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Preparation, ...]]:
            return (animated_paths(owner) if evaluated is None else Ok(())).bind(partial(found, owner))

        owners = scene.compositor_effects if scene.render.use_compositing else ()
        return accumulated(animated(owner) for owner in owners if owner in placed or owner in stacks).map(lambda rows: tuple(chain.from_iterable(rows)))

    def render(self, scene: bpy.types.Scene, call: RenderCall | None = None, /, *, namespace: str, finished: FrameFinished | None = None) -> Outcome[tuple[Written, ...]]:
        """Renders part of a scene with its effects and puts the scene back as it was.

        Args:
            scene: Scene to render.
            call: Part to render, `None` for a still of the current frame as the scene is set.
            namespace: Owner of the effects, an add-on's `manifest.id` or a script's own.
            finished: Called with each frame once its last file is on disk and while its picture is in the scene's render slot.

        Returns:
            Every file the render wrote, or the faults of an effect, the render, a path or `finished`.
        """
        return run_render_steps(self.steps(scene, call, namespace=namespace, finished=finished))

    def steps(self, scene: bpy.types.Scene, call: RenderCall | None = None, /, *, namespace: str, finished: FrameFinished | None = None) -> RenderSteps[tuple[Written, ...]]:
        """Renders as `render` does, asking for each run of Blender's own."""
        part = call or RenderCall()
        held = msgspec.structs.replace(part, layers=None, camera=None, region=None, values=())

        def prepared(_: None, staged: tuple[Preparation, ...], rasters: tuple[Raster, Raster] | None) -> RenderSteps[tuple[Written, ...]]:
            job = _StagedJob(scene, namespace, self.precision, rasters, partial(self._targets, scene, namespace))
            ready = job.targets(evaluated_scene(scene)) if staged and part.frames is None else Ok(staged)
            return (yield from continued(ready, lambda entries: job.rendered(held, entries, finished) if entries else render_steps(scene, held, namespace=namespace, finished=finished)))

        def entered() -> RenderSteps[tuple[Written, ...]]:
            with render_overrides(scene, part) as ready:
                found = combined(ready, self._targets(scene, namespace), stated_rasters(scene, namespace)).outcome
                return (yield from continued(found, lambda rows: within(partial(render_context, scene), prepared(*rows))))

        return within(lambda: bpy.context.temp_override(scene=scene), entered())


class PreparedStages:
    """Prepares each view and retains images until the native frame finishes."""

    __slots__ = ("images", "precision", "rasters", "staging", "states")

    def __init__(self, staging: StagedScene, precision: Precision, rasters: tuple[Raster, Raster] | None) -> None:
        """Keep the input rasters and preparation state for this scene."""
        self.staging, self.precision, self.rasters = staging, precision, rasters
        self.images: dict[SceneFrame, list[bpy.types.Image]] = {}
        self.states: dict[tuple[str, str], object] = {}

    def image(self, path: Path, buffers: tuple[tuple[str, OpenImageIO.ImageBuf], ...]) -> Outcome[bpy.types.Image]:
        """Writes prepared pixels as one EXR part per view and loads them as one premultiplied data image, multiview across views."""
        views = tuple(name for name, _ in buffers)
        headed = len(views) > 1

        parts = tuple(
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
            return load_image(held, ImageSettings(colorspace=space.getName(), alpha_mode="PREMUL"), check_existing=False, scope=self.staging.scope).bind(tagged)

        return color_space(self.staging.config, PyOpenColorIO.ROLE_DATA).bind(lambda space: emitted(path, parts).bind(lambda held: loaded(held, space))).map(recorded)

    def stage(self, target: Preparation, path: Path, camera: Raster, keys: tuple[Identifier, ...]) -> Outcome[Authored]:
        """Prepares every view of an effect from the captured pixels, its values at this frame, and its camera frame."""
        namespace, record = self.staging.namespace, target.record.record
        place = "/".join((target.entry.name, *(tag.key for node in target.nodes for tag in OwnershipTag.read(namespace, node).to_list())))
        prepared_path = path.with_stem(f"{path.stem}_{content_hash(Stage, place).hex()}_prepared")

        def planes(file: Multilayer, view: str, names: tuple[Identifier, ...]) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
            layers = {layer.name: layer for layer in file.layers if file.parts[layer.part].get_string_attribute("view") == view}
            found = accumulated(present(file.path, f"{key} of view {view!r}", layers.get(key)) for key in names)
            return found.bind(lambda selected: file.planes(layer.picked(("R", "G", "B", "A")) for layer in selected))

        def views(evaluated: bpy.types.Scene, owner: Owner, file: Multilayer, geometry: Multilayer, pictures: Multilayer | None) -> Outcome[Authored]:
            def view(layer: Layer) -> Outcome[tuple[str, Option[Prepared], tuple[Raster, Raster]]]:
                spec = file.parts[layer.part]
                name = spec.get_string_attribute("view")

                def prepared(image: OpenImageIO.ImageBuf, bounds: NDArray[numpy.float32], values: tuple[NDArray[numpy.float32], ...]) -> Outcome[tuple[str, Option[Prepared], tuple[Raster, Raster]]]:
                    left, bottom, right, top = bounds[0, 0]
                    region = Rectangle(left=float(left), bottom=float(bottom), right=float(right), top=float(top))

                    def projected(source: Rectangle) -> Rectangle:
                        factor = max(source.right - source.left, source.top - source.bottom)
                        return Rectangle(
                            left=source.left + region.left * factor, bottom=source.bottom + region.bottom * factor, right=source.left + region.right * factor, top=source.bottom + region.top * factor
                        )

                    covered = region if self.rasters is None else projected(self.rasters[0].bounds)
                    rasters = (Raster(bounds=covered, shape=(spec.height, spec.width)), camera)
                    stage = Stage(
                        namespace=namespace,
                        name=place,
                        config=self.staging.config,
                        image=image,
                        rasters=rasters,
                        scene=evaluated,
                        precision=self.precision,
                        state=self.states.get((place, name)),
                        layer=target.layer.name if target.layer is not None else None,
                        pictures=dict(zip(keys, values, strict=True)),
                    )

                    held: Outcome[Option[Prepared]] = record.prepare(stage) if isinstance(record, StagedEffect) else Ok(NOTHING)

                    def stateless(found: Option[Prepared]) -> Option[Prepared]:
                        match found.to_optional():
                            case Stateful(image=picture, state=state):
                                self.states[place, name] = state
                                return Some(picture)
                            case _:
                                return found

                    return held.map(lambda found: (name, stateless(found), rasters))

                values = Ok(()) if pictures is None else planes(pictures, name, keys)
                bounds = planes(geometry, name, ("bounds",)).map(lambda held: held[0])
                return combined(checked(OpenImageIO.ImageBuf(str(path), layer.part, 0)), bounds, values).bind(prepared)

            return accumulated(map(view, file.layers)).bind(lambda found: self.published(prepared_path, target, owner, found))

        def ready(found: tuple[Owner, bpy.types.NodeTree]) -> Outcome[Authored]:
            pictures = Multilayer.read(path.with_stem(f"{path.stem}_pictures")) if keys else Ok(None)
            files = combined(Multilayer.read(path), Multilayer.read(path.with_stem(f"{path.stem}_geometry")), pictures)
            return files.bind(partial(views, evaluated_scene(self.staging.scene), found[0]))

        return self.staging.resolved(target.entry, target.nodes, scope=self.staging.scope if target.nodes else None).bind(ready)

    def published(self, path: Path, target: Preparation, owner: Owner, views: tuple[tuple[str, Option[Prepared], tuple[Raster, Raster]], ...]) -> Outcome[Authored]:
        """Enters measured values into the entry, or builds and assigns its job-owned group over the prepared image, answering the group and inputs each frame assigns."""
        namespace, effect, structure = self.staging.namespace, target.effect, target.effect.structure(target.record)

        def measured(prepared: Option[Prepared], rasters: tuple[Raster, Raster]) -> tuple[OpenImageIO.ImageBuf | None, tuple[Raster, Raster], Mapping[Identifier, Value]]:
            match prepared.to_optional():
                case OpenImageIO.ImageBuf() as image:
                    return image, rasters, {}
                case Estimate(value=OpenImageIO.ImageBuf() as image):
                    return image, rasters, {}
                case (Raster() as data, Raster() as camera):
                    return None, (data, camera), {}
                case Mapping() as members:
                    return None, rasters, members
                case _:
                    return None, rasters, {}

        plan = tuple((name, *measured(prepared, rasters)) for name, prepared, rasters in views)
        images = tuple((name, image) for name, image, _, _ in plan if image is not None)

        def owned_tree(group: bpy.types.NodeTree) -> bpy.types.NodeTree:
            def release(tree: bpy.types.NodeTree) -> None:
                self.staging.scope.callback(bpy.data.node_groups.remove, tree)

            seq.iter(release)(tree for tree in nested((group,)) if tree.is_runtime_data)
            return group

        def grouped_tree(image: bpy.types.Image | None) -> Outcome[bpy.types.NodeTree]:
            def view(name: str, buffer: OpenImageIO.ImageBuf | None, rasters: tuple[Raster, Raster]) -> Outcome[NodeGroup]:
                shown = None if buffer is None or image is None else IdName.of(image)
                context = GroupContext(scene=self.staging.scene, namespace=namespace, config=self.staging.config, view_layer=target.view_layer, rasters=rasters, image=shown)
                return effect_group(effect, structure, context).map(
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
                    .bind(lambda group: group.install(namespace, source=self.staging.scene))
                    .map(owned_tree)
                    .bind(lambda tree: PlacedEffect(effect=effect, scene=self.staging.scene, owner=owner, namespace=namespace).codec.write(tree, structure).map(lambda _: tree))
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
            return wrote.bind(lambda _: Authored.of(target.entry))

        shown: Outcome[bpy.types.Image | None] = self.image(path, images) if images else Ok(None)
        return shown.bind(grouped_tree).bind(placed)

    def freed(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Releases decoded staged buffers while keeping their EXR sources available."""
        seq.iter(lambda image: image.buffers_free())(self.images.get(SceneFrame.of(scene), ()) if scene.session_uid == self.staging.scene.session_uid else ())
        return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StagedRender"]
