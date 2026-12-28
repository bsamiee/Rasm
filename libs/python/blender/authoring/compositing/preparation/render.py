"""Selects compositor effects with CPU preparation for native renders."""

from collections.abc import Callable
from contextlib import ExitStack
from itertools import chain
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.compositing.effects.camera_inputs import CameraFrame
from rasm.compositing.effects.entries import EXECUTING
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import requires_preparation
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.preparation.graph import Authored, Preparation, StagedScene
from rasm.compositing.preparation.images import PreparedStages
from rasm.compositing.preparation.stacks import stack_stages
from rasm.compositing.stacks.store import LayerStackService, stacked_by
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.rasters.frames import Raster
from rasm.rasters.sampling.integration import Precision
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.render.capture.results import frame_delivery, RENDER_ORIGINS
from rasm.render.capture.stored_passes import StoredPasses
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
                framed = msgspec.structs.replace(camera, aspect=float(rasters[0].step[0] / rasters[0].step[1]), scale=1.0) if self.inputs.rasters.is_some() else camera
                prepared = {held.entry: held for held in original}

                def staged_entry(target: Preparation) -> Outcome[None]:
                    return self.staging.prefix(target, path, framed).bind(lambda _: self.inputs.stage(target, path, rasters[1])).map(lambda held: prepared.update({held.entry: held}))

                with replaying(f"{addon.manifest.id}_prefix", lambda source, layer: self.held_passes(source, sample.frame).map(lambda found: found.get(layer))) as engine:
                    entered = engine.bind(lambda name: engined(self.staging.sources, name, lambda: completed(map(staged_entry, targets))))
                return entered.map(lambda _: self.prepared.update({sample.frame: tuple(prepared.values())}))

            return combined(CameraFrame.of(addon, scene), render_rasters(scene, addon.manifest.id)).bind(prepare)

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

    rows: SceneEffects
    stacks: Option[Callable[[Addon], Outcome[LayerStackService]]] = NOTHING
    precision: Precision = Precision()

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers effect entries, frame sizing, and the native result callbacks."""
        return (self.rows, EXECUTING, RENDER_ORIGINS)

    @staticmethod
    def declarations(_addon: Addon, /) -> Declarations:
        """Acquires nothing of its own, its prerequisites holding what it reads."""
        return ()

    def prepares(self, addon: Addon, scene: bpy.types.Scene, /) -> Outcome[bool]:
        """Whether a render-enabled effect of the scene prepares its image outside the compositor."""
        return self.targets(addon, scene).map(bool)

    def targets(self, addon: Addon, scene: bpy.types.Scene, /) -> Outcome[tuple[Preparation, ...]]:
        """Finds render-enabled preparations, including nested stages whose gates can animate."""

        def discovered(stacks: Option[LayerStackService]) -> Outcome[tuple[Preparation, ...]]:
            direct = {held.entry: held.row for held in self.rows.owned(addon, scene)}

            def entry(held: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Preparation, ...]]:
                match direct.get(held), stacks:
                    case CompositorEffect() as row, _:
                        return row.read(addon, held).map(lambda record: ((held, ((), row, record, {})),) if requires_preparation(record) else ())
                    case _, Some(stack):
                        return stacked_by(addon, held.node_group).map(lambda tree: stack_stages(stack, tree).map(lambda found: tuple((held, target) for target in found))).default_value(Ok(()))
                    case _:
                        return Ok(())

            return accumulated(entry(held) for held in scene.compositor_effects if held.enable_for_render).map(lambda found: tuple(target for entries in found for target in entries))

        return self.stacks.map(lambda bind: bind(addon).map(Some)).default_value(Ok(NOTHING)).bind(discovered) if scene.render.use_compositing else Ok(())

    def rendered(self, addon: Addon, scene: bpy.types.Scene, call: RenderCall, /, *, finished: FrameFinished | None = None) -> Outcome[tuple[Written, ...]]:
        """Renders a scene through its staged entries, else natively, and returns the files it wrote."""
        delivered = frame_delivery(addon, scene, layers=call.layers) if finished is None else finished
        held = msgspec.structs.replace(call, layers=None, camera=None, region=None, values=())

        def prepared(staged: tuple[Preparation, ...], rasters: tuple[Raster, Raster] | None) -> Outcome[tuple[Written, ...]]:
            job = _StagedJob(addon, scene, self.precision, rasters)
            ready = job.staging.active(staged) if staged and call.frames is None else Ok(staged)
            return ready.bind(lambda entries: job.rendered(held, entries, delivered) if entries else NativeRenderer().rendered(addon, scene, held, finished=delivered))

        with render_scope(scene, call) as ready:
            return ready.bind(lambda _: combined(self.targets(addon, scene), stated_rasters(scene, addon.manifest.id))).bind(prepared)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StagedRender"]
