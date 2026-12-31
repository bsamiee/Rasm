"""A render whose effects first need pictures of the frames below them, prepared view by view and kept until the frame is done."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from dataclasses import dataclass, field
from functools import partial
from itertools import chain
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression import Error, Ok, Option
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import Prepared, Stage, StagedEffect, Stateful
from rasm.compositing.effects.entries import entry_codec, staged
from rasm.compositing.effects.graphs import CameraFrame, effect_group, GroupContext
from rasm.compositing.preparation.graph import Authored, evaluated_scene, Owner, Preparation, stack_stages, staged_entry, StagedScene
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
from rasm.rasters.color.processors import color_space
from rasm.rasters.files.buffers import checked, pixels
from rasm.rasters.files.images import emitted, Subimage
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.rasters.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Estimate, Precision
from rasm.records.faults import accumulated, combined, completed, Fault, keyed, Outcome, present, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.progress import continued, each, within
from rasm.records.transactions import unwrap
from rasm.render.capture.stored_passes import StoredPasses
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT, Enabled
from rasm.render.execution.render import FrameFinished, NATIVE_RENDERER, render_context, render_handlers, render_overrides, RenderCall, RenderSteps, run_render_steps
from rasm.render.execution.replay import PassSource, replaying, ScenePasses
from rasm.render.files.written import Written
from rasm.render.resolution.framing import render_rasters, stated_rasters

# --- [TYPES] ----------------------------------------------------------------------------


class StagedRender(msgspec.Struct, frozen=True, kw_only=True):
    """Renders as `render` does, after effects of a catalog have prepared the images they compute outside the compositor, frame by frame."""

    catalog: EffectCatalog
    precision: Precision = Precision()

    def prepares(self, scene: bpy.types.Scene, /, *, namespace: str) -> Outcome[bool]:
        """Whether an effect the scene renders with prepares its image outside the compositor."""
        return self._targets(scene, namespace).map(bool)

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

        def prepared(_: None, targets: tuple[Preparation, ...], rasters: tuple[Raster, Raster] | None) -> RenderSteps[tuple[Written, ...]]:
            job = _StagedJob(StagedScene(scene, namespace), self.precision, rasters, partial(self._targets, scene, namespace))
            ready = job.targets(evaluated_scene(scene)) if targets and part.frames is None else Ok(targets)
            return (yield from continued(ready, lambda entries: job.rendered(held, entries, finished) if entries else NATIVE_RENDERER.steps(scene, held, namespace=namespace, finished=finished)))

        def entered() -> RenderSteps[tuple[Written, ...]]:
            with render_overrides(scene, part) as ready:
                found = combined(ready, self._targets(scene, namespace), stated_rasters(scene, namespace)).outcome
                return (yield from continued(found, lambda rows: within(partial(render_context, scene), prepared(*rows))))

        return within(lambda: bpy.context.temp_override(scene=scene), entered())

    def _targets(self, scene: bpy.types.Scene, namespace: str, evaluated: bpy.types.Scene | None = None, /) -> Outcome[tuple[Preparation, ...]]:
        """Finds the effects to prepare, nested ones included: what runs in an evaluated copy of the scene, or without one all that could at some frame."""
        effects = SceneEffects(scene, self.catalog, namespace)

        placed = {held.owner: held for held in effects.entries() if issubclass(held.effect.record, StagedEffect)}
        stacks = {held.owner: held for held in SceneStacks(effects).entries()}

        def found(owner: bpy.types.SceneCompositorEffect, paths: tuple[str, ...]) -> Outcome[tuple[Preparation, ...]]:
            flagged = owner if evaluated is None else evaluated.compositor_effects[owner.name]
            if not flagged.enable_for_render and Enabled.RENDER not in paths:
                return Ok(())
            if owner in stacks:
                return stack_stages(stacks[owner], owner, evaluated)
            held = placed[owner]
            now = (held if evaluated is None else held.at(evaluated)).read()
            return now.map(lambda entry: (Preparation(entry=owner, effect=held.effect, record=entry),) if staged_entry(entry, animated=bool(paths)) else ())

        def animated(owner: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Preparation, ...]]:
            return (animated_paths(owner) if evaluated is None else Ok(())).bind(partial(found, owner))

        owners = scene.compositor_effects if scene.render.use_compositing else ()
        return accumulated(animated(owner) for owner in owners if owner in placed or owner in stacks).map(lambda rows: tuple(chain.from_iterable(rows)))


@dataclass(slots=True, eq=False)
class _StagedJob:
    """Prepares each view and holds its passes, images and effect groups for frame replay."""

    staging: StagedScene
    precision: Precision
    rasters: tuple[Raster, Raster] | None
    targets: Callable[[bpy.types.Scene], Outcome[tuple[Preparation, ...]]]
    passes: dict[tuple[int, int], ScenePasses] = field(default_factory=dict, init=False)
    prepared: dict[int, tuple[Authored, ...]] = field(default_factory=dict, init=False)
    images: dict[SceneFrame, list[bpy.types.Image]] = field(default_factory=dict, init=False)
    states: dict[tuple[str, str], object] = field(default_factory=dict, init=False)

    # --- [REPLAY]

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
            case True, (_, *_) as held, True:
                return self.restored(held)
            case True, (first, *_), False:
                return Error(Fault.of(Reason.UNMET, scene, first.entry.name, member="use_lock_interface"))
            case _:
                return Ok(None)

    # --- [RENDERING]

    def frame(self, directory: Path, sample: SceneFrame, passes: PassSource | StoredPasses, original: tuple[Authored, ...], /) -> RenderSteps[None]:
        """Reads the passes of a frame under the authored groups and engines, then prepares each staged entry from the picture that enters it."""
        scene, namespace, path = self.staging.scene, self.staging.namespace, directory / f"{sample.frame}_entering.exr"

        def read(source: bpy.types.Scene) -> RenderSteps[None]:
            found = (yield from passes.steps(source, sample)) if isinstance(passes, StoredPasses) else passes(source, sample.frame)
            return found.map(lambda held: self.passes.update({(sample.frame, source.session_uid): held}))

        def selected(targets: tuple[Preparation, ...]) -> Outcome[tuple[Authored, ...]]:
            def prepare(camera: CameraFrame, rasters: tuple[Raster, Raster]) -> Outcome[tuple[Authored, ...]]:
                def stage(target: Preparation) -> Outcome[Authored]:
                    return self.staging.prefix(target, path, camera).bind(partial(self.stage, target, path, rasters[1]))

                with replaying(f"{namespace}_prefix", self.staging.sources, lambda source, layer: self.held_passes(source, sample.frame).map(lambda found: found.get(layer))) as entered:
                    return entered.bind(lambda _: completed(map(stage, targets)))

            return combined(CameraFrame.of(scene, namespace), render_rasters(scene, namespace)).bind(prepare) if targets else Ok(())

        def retained(changed: tuple[Authored, ...]) -> None:
            self.prepared[sample.frame] = tuple({held.entry: held for held in chain(original, changed)}.values())

        ready = self.restored(original).map(lambda _: seq.iter(sample.apply)(self.staging.sources))
        held = yield from continued(ready, lambda _: each(self.staging.sources, read))
        return held.bind(lambda _: self.targets(evaluated_scene(scene))).bind(selected).map(retained).bind(lambda _: self.freed(scene))

    def rendered(self, call: RenderCall, targets: tuple[Preparation, ...], finished: FrameFinished | None, /) -> RenderSteps[tuple[Written, ...]]:
        """Prepares and renders one frame after another, or every frame of a movie before its render."""
        scene, namespace = self.staging.scene, self.staging.namespace
        replayed = msgspec.structs.replace(call, passes=self.held_passes)

        def prepared(spans: tuple[range | None, ...], authored: tuple[Authored, ...]) -> RenderSteps[tuple[Written, ...]]:
            hooks = ((bpy.app.handlers.frame_change_pre, self.selected), (bpy.app.handlers.render_post, self.freed))
            with staged(*self.staging.sources), self.staging.scope, ExitStack() as rollback, render_handlers(scene, *hooks) as faults:
                rollback.callback(lambda: unwrap(self.restored(authored)))

                def run(span: range | None) -> RenderSteps[tuple[Written, ...]]:
                    samples = (SceneFrame.of(scene),) if span is None else tuple(map(SceneFrame, span))
                    self.passes.clear()
                    self.prepared.clear()
                    with TemporaryDirectory(dir=bpy.app.tempdir) as folder:
                        passes = call.passes or StoredPasses(folder=Path(folder, "passes"))

                        def framed(_: object) -> RenderSteps[tuple[Written, ...]]:
                            seq.iter(samples[0].apply)(self.staging.sources)
                            return NATIVE_RENDERER.steps(scene, msgspec.structs.replace(replayed, frames=span), namespace=namespace, finished=finished)

                        made = yield from each(samples, lambda sample: self.frame(Path(folder), sample, passes, authored))
                        return (yield from continued(made, framed))

                files = (yield from each(spans, run)).map(lambda groups: tuple(chain.from_iterable(groups)))
                return files.bind(lambda wrote: Error((faults[0], *faults[1:])) if faults else Ok(wrote))

        entries = accumulated(Authored.of(entry) for entry in dict.fromkeys(target.entry for target in targets))
        return (yield from continued(combined(replayed.spans(scene), entries).outcome, lambda held: prepared(*held)))

    # --- [PREPARATION]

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

        def loaded(space: PyOpenColorIO.ColorSpace) -> Outcome[bpy.types.Image]:
            settings = ImageSettings(colorspace=space.getName(), alpha_mode="PREMUL")
            return emitted(path, parts).bind(lambda held: load_image(held, settings, check_existing=False, scope=self.staging.scope))

        def recorded(live: bpy.types.Image) -> bpy.types.Image:
            self.images.setdefault(SceneFrame.of(self.staging.scene), []).append(live)
            return live

        image = color_space(self.staging.config, PyOpenColorIO.ROLE_DATA).bind(loaded)
        if headed:
            image = image.bind(lambda live: write(live, {"use_multiview": True, "views_format": "INDIVIDUAL"}).map(lambda _: live))
        return image.map(recorded)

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
            def view(layer: Layer) -> Outcome[tuple[str, OpenImageIO.ImageBuf | None, tuple[Raster, Raster], Mapping[Identifier, Value]]]:
                spec = file.parts[layer.part]
                name = spec.get_string_attribute("view")

                def prepared(
                    image: OpenImageIO.ImageBuf, bounds: NDArray[numpy.float32], values: tuple[NDArray[numpy.float32], ...]
                ) -> Outcome[tuple[str, OpenImageIO.ImageBuf | None, tuple[Raster, Raster], Mapping[Identifier, Value]]]:
                    left, bottom, right, top = map(float, bounds[0, 0])
                    source = Rectangle() if self.rasters is None else self.rasters[0].bounds
                    factor = max(source.size)
                    covered = Rectangle(left=source.left + left * factor, bottom=source.bottom + bottom * factor, right=source.left + right * factor, top=source.bottom + top * factor)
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

                    def measured(found: Option[Prepared]) -> tuple[str, OpenImageIO.ImageBuf | None, tuple[Raster, Raster], Mapping[Identifier, Value]]:
                        match found.to_optional():
                            case Stateful(image=picture, state=state):
                                self.states[place, name] = state
                                return name, picture, rasters, {}
                            case (OpenImageIO.ImageBuf() as picture) | Estimate(value=OpenImageIO.ImageBuf() as picture):
                                return name, picture, rasters, {}
                            case (Raster() as data, Raster() as frame):
                                return name, None, (data, frame), {}
                            case Mapping() as members:
                                return name, None, rasters, members
                            case _:
                                return name, None, rasters, {}

                    return record.prepare(stage).map(measured)

                values = Ok(()) if pictures is None else planes(pictures, name, keys)
                bounds = planes(geometry, name, ("bounds",)).map(lambda held: held[0])
                return combined(checked(OpenImageIO.ImageBuf(str(path), layer.part, 0)), bounds, values).bind(prepared)

            return accumulated(map(view, file.layers)).bind(lambda found: self.published(prepared_path, target, owner, found))

        def ready(found: tuple[Owner, bpy.types.NodeTree]) -> Outcome[Authored]:
            pictures = Multilayer.read(path.with_stem(f"{path.stem}_pictures")) if keys else Ok(None)
            files = combined(Multilayer.read(path), Multilayer.read(path.with_stem(f"{path.stem}_geometry")), pictures)
            return files.bind(partial(views, evaluated_scene(self.staging.scene), found[0]))

        return self.staging.resolved(target.entry, target.nodes, scope=self.staging.scope if target.nodes else None).bind(ready)

    def published(
        self, path: Path, target: Preparation, owner: Owner, plan: tuple[tuple[str, OpenImageIO.ImageBuf | None, tuple[Raster, Raster], Mapping[Identifier, Value]], ...]
    ) -> Outcome[Authored]:
        """Enters measured values into the entry, or builds and assigns its job-owned group over the prepared image, answering the group and inputs each frame assigns."""
        namespace, effect, structure = self.staging.namespace, target.effect, target.effect.structure(target.record)
        images = tuple((name, image) for name, image, _, _ in plan if image is not None)

        def grouped_tree(image: bpy.types.Image | None) -> Outcome[bpy.types.NodeTree]:
            def view(name: str, buffer: OpenImageIO.ImageBuf | None, rasters: tuple[Raster, Raster]) -> Outcome[NodeGroup]:
                shown = None if buffer is None or image is None else IdName.of(image)
                context = GroupContext(scene=self.staging.scene, namespace=namespace, config=self.staging.config, view_layer=target.view_layer, rasters=rasters, image=shown)
                return effect_group(effect, target.record, context, scope=self.staging.scope).map(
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
                    .bind(lambda group: group.install(namespace, source=self.staging.scene, scope=self.staging.scope))
                    .bind(lambda tree: entry_codec(namespace, effect).write(tree, structure).map(lambda _: tree))
                )

            with bpy.context.temp_override(scene=self.staging.scene):
                return accumulated(view(name, buffer, rasters) for name, buffer, rasters, _ in plan).bind(composed)

        def placed(tree: bpy.types.NodeTree) -> Outcome[Authored]:
            wrote = (
                KeyedTree
                .used_by(owner, namespace)
                .bind(lambda keys: keyed((key, keys.value(owner, key)) for key in keys.sockets.inputs if key != COLOR_INPUT.key))
                .bind(lambda held: write(owner, {"node_group": tree}).bind(lambda _: KeyedTree.of(tree, namespace).write(owner, held)))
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
