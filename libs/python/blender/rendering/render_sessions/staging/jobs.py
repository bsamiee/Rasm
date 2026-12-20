"""Frame preparation and native replay across a single render request."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import lru_cache
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option
from expression.collections import seq
import msgspec

from rasm.addons.lifecycle.callbacks import SceneHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import each
from rasm.compositing.effects.camera_inputs import CameraFrame
from rasm.datablocks.evaluation.depsgraph import SceneSample
from rasm.rasters.geometry.frames import Raster
from rasm.rasters.sampling.integration import Precision
from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_sessions.capture.passes import capture_passes
from rasm.render_sessions.execution.engine import Engine, engined, Tile
from rasm.render_sessions.execution.render import native, RenderCall
from rasm.render_sessions.staging.graph import Authored, Preparation, StagedScene
from rasm.render_sessions.staging.preparation import PreparedStages
from rasm.render_sessions.staging.replay import Replay

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


class StagedJob:
    """Prepares a frame range and replays its captured passes through one native render."""

    __slots__ = ("inputs", "prepared", "replay", "staging")

    def __init__(self, identity: Identity, scene: bpy.types.Scene, precision: Precision, rasters: Option[tuple[Raster, Raster]] = NOTHING) -> None:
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

            return self.staging.copied(self.staging.scope, frozenset(entry for entry, target in targets if target[0])).bind(
                lambda _: joined(prepare, CameraFrame.of(self.staging.identity, self.staging.scene), reference)
            )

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
                seq.iter(lambda source: SceneSample.preserve(rollback, source))(self.staging.sources)
                rollback.callback(self.staging.identity.telemetry.reported(self.restored), authored)

                def completed() -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                    def framed(_: tuple[None, None]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                        seq.iter(SceneSample(frames[0], subframe).apply)(self.staging.sources)
                        return native(self.staging.identity, scene, call)

                    return paired(
                        rollback.enter_context(SceneHandler(handlers=bpy.app.handlers.frame_change_pre, body=self.selected).held(self.staging.identity)),
                        rollback.enter_context(SceneHandler(handlers=bpy.app.handlers.render_post, body=self.inputs.freed).held(self.staging.identity)),
                    ).bind(framed)

                def delivered(name: str) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                    def stage(frame: int) -> Outcome[None]:
                        return self.frame(directory, SceneSample(frame, subframe), name, authored, staged, call, spill=len(frames) > 1).bind(lambda _: self.inputs.freed(scene))

                    try:
                        staged_frames = each(stage, frames)
                    finally:
                        loaded.cache_clear()
                    return staged_frames.bind(lambda _: engined(self.staging.sources, name, completed))

                return engine.bind(delivered)

        return joined(prepared, call.frames(scene), accumulated(Authored.of(entry) for entry in dict.fromkeys(target[0] for target in staged)))


__all__ = ["StagedJob"]
