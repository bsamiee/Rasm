"""Selects compositor effects with CPU preparation for native renders."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import lru_cache, partial
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.addons.lifecycle.callbacks import SceneHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import each
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.compositing.effects.camera_inputs import CameraFrame
from rasm.compositing.effects.entries import EXECUTING
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import requires_preparation
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.stacks.service import LayerStackService, stacked_by
from rasm.compositing.stacks.staging import stack_stages
from rasm.datablocks.evaluation.depsgraph import SceneSample
from rasm.rasters.geometry.frames import Raster
from rasm.rasters.sampling.integration import Precision
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_sessions.capture.passes import capture_passes
from rasm.render_sessions.capture.results import RENDER_ORIGINS
from rasm.render_sessions.execution.engine import Engine, engined, Tile
from rasm.render_sessions.execution.render import NativeRenderer, render_scope, RenderCall
from rasm.render_sessions.staging.graph import Authored, Preparation, StagedScene
from rasm.render_sessions.staging.preparation import PreparedStages
from rasm.render_sessions.staging.replay import Replay

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class _StagedJob:
    """Prepares a frame range and replays its captured passes through one native render."""

    __slots__ = ("inputs", "prepared", "replay", "staging")

    def __init__(self, identity: Identity, scene: bpy.types.Scene, precision: Precision, rasters: Option[tuple[Raster, Raster]]) -> None:
        """Collect the scene, precision and optional raster sizes for a staged render."""
        self.staging = StagedScene(identity, scene)
        self.inputs = PreparedStages(self.staging, precision, rasters)
        self.replay = Replay()
        self.prepared: dict[int, tuple[Authored, ...]] = {}

    @staticmethod
    def restored(groups: tuple[Authored, ...]) -> Outcome[None]:
        """Assigns entry groups and inputs."""
        return accumulated(held.assigned() for held in groups).map(lambda _: None)

    def selected(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Assigns the current frame's prepared groups and inputs from `frame_change_pre` only while `use_lock_interface` protects main-thread state."""
        match scene.session_uid == self.staging.scene.session_uid, self.prepared.get(scene.frame_current, ()), scene.render.use_lock_interface:
            case True, (first, *rest), True:
                return self.restored((first, *rest))
            case True, (first, *_), False:
                return Error(Fault.of(Reason.UNMET, scene, first.entry.name, member="use_lock_interface"))
            case _:
                return Ok(None)

    def frame(self, directory: Path, sample: SceneSample, engine: str, original: tuple[Authored, ...], staged: tuple[Preparation, ...], call: RenderCall, *, spill: bool) -> Outcome[None]:
        """Captures the frame render once under the authored groups and engines, then prepares each staged entry from its replayed prefix."""
        path = directory / f"{sample.frame}_entering.exr"
        raw = call.raw if sample.subframe == 0.0 else None

        def captured(source: bpy.types.Scene) -> Outcome[None]:
            receipt = directory / f"{sample.frame}_{source.session_uid}_passes.exr"
            return (
                capture_passes(self.staging.identity, source, sample.frame, receipt, self.staging.config, subframe=sample.subframe).bind(lambda _: self.replay.captured(receipt, source, sample))
                if raw is None
                else raw(source, sample.frame).bind(lambda tiles: self.replay.remember(receipt.with_suffix(".npz"), source, sample, tiles, spill=spill))
            )

        def selected(targets: tuple[Preparation, ...]) -> Outcome[None]:
            if not targets:
                self.prepared[sample.frame] = original
                return Ok(None)
            reference = self.inputs.rasters.map(Ok).default_with(lambda: FrameSize().bound(self.staging.identity).bind(lambda framed: framed.rasters(self.staging.scene)))

            def prepare(camera: CameraFrame, rasters: tuple[Raster, Raster]) -> Outcome[None]:
                framed = msgspec.structs.replace(camera, aspect=float(rasters[0].step[0] / rasters[0].step[1]), scale=1.0) if self.inputs.rasters.is_some() else camera
                prepared = {held.entry: held for held in original}

                def staged_entry(target: Preparation) -> Outcome[None]:
                    return self.staging.prefix(target, path, framed).bind(lambda _: self.inputs.stage(target, path, rasters[1])).map(lambda held: prepared.update({held.entry: held}))

                return engined(self.staging.sources, engine, lambda: each(staged_entry, targets)).map(lambda _: self.prepared.update({sample.frame: tuple(prepared.values())}))

            return combined(CameraFrame.of(self.staging.identity, self.staging.scene), reference).bind(prepare)

        return (
            self
            .restored(original)
            .map(lambda _: seq.iter(sample.apply)(self.staging.sources))
            .bind(lambda _: each(captured, self.staging.sources))
            .bind(lambda _: self.staging.active(staged) if call.animation else Ok(staged))
            .bind(selected)
        )

    def rendered(self, call: RenderCall, staged: tuple[Preparation, ...]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Prepares the requested frames, then replays them through the native render under one scoped engine."""
        scene = self.staging.scene
        subframe = 0.0 if call.animation else scene.frame_subframe

        @lru_cache(maxsize=1)
        def loaded(reader: Callable[[str], Outcome[tuple[Tile, ...]]], layer: str) -> Outcome[tuple[Tile, ...]]:
            return reader(layer)

        def read(source: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[tuple[Tile, ...]]:
            sample = SceneSample.of(scene)
            reader = self.replay.reader(sample, source)
            return Ok(()) if reader is None else loaded(reader, layer.name)

        def prepared(frames: range, authored: tuple[Authored, ...]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with self.staging.held() as scope, Engine.replayed(self.staging.identity, "staged_render", read) as engine, ExitStack() as rollback:
                directory = Path(scope.enter_context(TemporaryDirectory(dir=bpy.app.tempdir)))
                rollback.callback(self.staging.identity.telemetry.reported(self.restored), authored)

                def completed() -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                    def framed(_: tuple[None, ...]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                        seq.iter(SceneSample(frames[0], subframe).apply)(self.staging.sources)
                        return NativeRenderer().rendered(self.staging.identity, scene, msgspec.structs.replace(call, raw=None))

                    hooks = ((bpy.app.handlers.frame_change_pre, self.selected), (bpy.app.handlers.render_post, self.inputs.freed))
                    return accumulated(rollback.enter_context(SceneHandler(handlers=handlers, body=body).held(self.staging.identity)) for handlers, body in hooks).bind(framed)

                def delivered(name: str) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                    def stage(frame: int) -> Outcome[None]:
                        return self.frame(directory, SceneSample(frame, subframe), name, authored, staged, call, spill=len(frames) > 1).bind(lambda _: self.inputs.freed(scene))

                    try:
                        staged_frames = each(stage, frames)
                    finally:
                        loaded.cache_clear()
                    return staged_frames.bind(lambda _: engined(self.staging.sources, name, completed))

                return engine.bind(delivered)

        return combined(call.frames(scene), accumulated(Authored.of(entry) for entry in dict.fromkeys(target[0] for target in staged))).bind(prepared)


class StagedRender(msgspec.Struct, frozen=True, kw_only=True):
    """Renders native frames with prepared compositor inputs for enabled CPU effects."""

    rows: SceneEffects
    stacks: Option[Callable[[Identity], Outcome[LayerStackService]]] = NOTHING
    precision: Precision = Precision()

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers effect entries, frame sizing, and the native result callbacks."""
        return (self.rows, EXECUTING, FrameSize.attachment, RENDER_ORIGINS)

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Acquires nothing of its own, its prerequisites holding what it reads."""
        return ()

    def prepares(self, identity: Identity, scene: bpy.types.Scene, /) -> Outcome[bool]:
        """Whether a render-enabled effect of the scene prepares its image outside the compositor."""
        return self.targets(identity, scene).map(bool)

    def targets(self, identity: Identity, scene: bpy.types.Scene, /) -> Outcome[tuple[Preparation, ...]]:
        """Finds render-enabled preparations, including nested stages whose gates can animate."""

        def discovered(stacks: Option[LayerStackService]) -> Outcome[tuple[Preparation, ...]]:
            direct = {held.entry: held.row for held in self.rows.owned(identity, scene)}

            def entry(held: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Preparation, ...]]:
                match direct.get(held), stacks:
                    case CompositorEffect() as row, _:
                        return row.read(identity, held).map(lambda record: ((held, ((), row, record, {})),) if requires_preparation(record) else ())
                    case _, Some(stack):
                        return stacked_by(identity, held.node_group).map(lambda tree: stack_stages(stack, tree).map(lambda found: tuple((held, target) for target in found))).default_value(Ok(()))
                    case _:
                        return Ok(())

            return accumulated(entry(held) for held in scene.compositor_effects if held.enable_for_render).map(lambda found: tuple(target for entries in found for target in entries))

        return self.stacks.map(lambda bind: bind(identity).map(Some)).default_value(Ok(NOTHING)).bind(discovered) if scene.render.use_compositing else Ok(())

    def rendered(self, identity: Identity, scene: bpy.types.Scene, call: RenderCall, /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Renders a scene through its staged entries, else natively."""
        replay = call.raw is not None and (call.animation or scene.frame_subframe == 0.0)
        held = msgspec.structs.replace(call, camera=NOTHING, values=())
        direct = partial(NativeRenderer().rendered, identity, scene, msgspec.structs.replace(held, raw=None))

        def prepared(staged: tuple[Preparation, ...]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            job = _StagedJob(identity, scene, self.precision, call.rasters)
            selected = Ok(staged) if call.animation else job.staging.active(staged)
            return selected.bind(lambda entries: job.rendered(held, entries) if replay or entries else direct())

        with render_scope(scene, call) as ready:
            return ready.bind(lambda _: self.targets(identity, scene)).bind(lambda staged: prepared(staged) if replay or staged else direct())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StagedRender"]
