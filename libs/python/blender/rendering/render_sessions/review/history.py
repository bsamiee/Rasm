"""Render history store: canonical EXR retention without re-hashing or config copying, preview tiling, and change signaling."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack, nullcontext
import datetime
from functools import partial
from pathlib import Path
from typing import ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.datablocks.evaluation.depsgraph import SceneSample
from rasm.datablocks.ids.blocks import released
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.snapshots.records import Snapshot, SNAPSHOT_DECODER
from rasm.editors.drawing.handlers import Signal
from rasm.editors.images.render_viewer import editor_image
from rasm.editors.resources.previews import PreviewKey, PREVIEWS
from rasm.image_data.color.views import viewed
from rasm.image_data.pixels.conversion import normalized
from rasm.rasters.color.viewing import converted_image, DisplayView
from rasm.rasters.files.buffers import fitted, rgba
from rasm.rasters.files.images import ImageFile
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import Dated, History, Retention
from rasm.records.stores import committed, content_hash, ContentHash, files_copied, RecordFile, removed
from rasm.render_sessions.capture.frames import combined, CompletedRender, RenderSource, stable_metadata_key
from rasm.render_sessions.capture.results import ResultRead
from rasm.render_sessions.execution.slots import RENDER_HISTORY
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue

# --- [MODELS] ---------------------------------------------------------------------------


class Renders(msgspec.Struct, frozen=True, kw_only=True):
    """Stored render hashes newest first under retention, with the note written on each, keyed by its file stem."""

    history: History[ContentHash] = History()
    notes: Mapping[str, str] = msgspec.field(default_factory=dict)
    origins: Mapping[str, tuple[str, RenderSource | None]] = msgspec.field(default_factory=dict)
    samples: Mapping[str, SceneSample] = msgspec.field(default_factory=dict)

    @property
    def names(self) -> Mapping[ContentHash, str]:
        """Stored render notes or newest-first `#n` labels."""
        return {entry.value: self.notes.get(entry.value.hex()) or f"#{index}" for index, entry in enumerate(self.history.past, 1)}

    def before(self, picked: str) -> Option[ContentHash]:
        """Returns the stored render a pick names by its key, else the one stored before the newest, else the newest: the frame a compare draws as before."""
        return (
            option
            .of_optional(next((entry for entry in self.history.past if entry.value.hex() == picked), None))
            .or_else_with(lambda: self.history.at(2).or_else_with(lambda: self.history.at(1)))
            .map(lambda entry: entry.value)
        )


# --- [CODECS] ---------------------------------------------------------------------------

RENDERS_DECODER: Final = msgspec.json.Decoder(Renders)

# --- [STATE] ----------------------------------------------------------------------------

SERVED: Final = Resource[dict[Path, Renders]](made=lambda _identity: nullcontext({}))
COMPLETED: Final = Resource[dict[Path, tuple[str, CompletedRender]]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))

# --- [OPERATIONS] -----------------------------------------------------------------------


def placed_file(source: Path, destination: Path) -> Outcome[None]:
    """Stores the render through an atomic hard link or copy."""
    return committed(destination, lambda stage: catch(stage.hardlink_to, exception=OSError)(source).map(lambda _: ()).or_else_with(lambda _: files_copied(((source, stage),)))).map(lambda _: None)


# --- [SERVICES] -------------------------------------------------------------------------


class RenderHistory(msgspec.Struct, frozen=True, kw_only=True):
    """Finished renders stored under retention from canonical single-EXR captures without re-hashing, each tiled for the preview collection."""

    # --- [STATE]

    key: ClassVar[Key] = "history"
    stored: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="stored_render", saved=Saved.USED)
    signal: ClassVar[Resource[Signal]] = Resource[Signal](made=lambda _identity: nullcontext(Signal()))

    # --- [STORAGE]

    @staticmethod
    def folder(identity: Identity) -> Path:
        """Returns the history folder under the extension user folder."""
        return identity.folder / RenderHistory.key

    @staticmethod
    def record(identity: Identity) -> RecordFile[Renders]:
        """Returns the history file."""
        return RecordFile(path=RenderHistory.folder(identity) / f"{RenderHistory.key}.json", decoder=RENDERS_DECODER)

    @staticmethod
    def frame(identity: Identity, key: ContentHash) -> Path:
        """Returns a stored render's frame path."""
        return RenderHistory.folder(identity) / f"{key.hex()}.exr"

    @staticmethod
    def snapshot(identity: Identity, key: ContentHash) -> RecordFile[Snapshot]:
        """Returns a stored render's settings snapshot file."""
        return RecordFile(path=RenderHistory.folder(identity) / f"{key.hex()}.json", decoder=SNAPSHOT_DECODER)

    @staticmethod
    def completed(identity: Identity, key: ContentHash, config: PyOpenColorIO.Config) -> Outcome[CompletedRender]:
        """Returns an explicitly selected immutable history file under the current ordinary-file color definitions."""
        path, cache, current = RenderHistory.frame(identity, key), COMPLETED[identity], config.getCacheID(config.getCurrentContext())
        stem = key.hex()

        def kept(renders: Renders, file: Multilayer) -> CompletedRender:
            space, raw = renders.origins.get(stem, (None, None))
            frame = CompletedRender.stored(file, config, space=option.of_optional(space), raw=option.of_optional(raw), sample=renders.samples.get(stem))
            cache[path] = current, frame
            return frame

        match cache.get(path):
            case (version, frame) if version == current:
                return Ok(frame)
            case _:
                return RenderHistory.held(identity).bind(lambda renders: Multilayer.read(path).map(partial(kept, renders)))

    @staticmethod
    def opened(identity: Identity, image: bpy.types.Image, config: PyOpenColorIO.Config) -> Outcome[Option[CompletedRender]]:
        """Returns an owned history image's immutable frame, absent for ordinary images."""
        return (
            RenderHistory.stored
            .marked(identity.manifest.id, image)
            .bind(lambda mark: mark.content)
            .map(lambda key: RenderHistory.completed(identity, key, config).map(Some))
            .default_value(Ok(NOTHING))
        )

    @staticmethod
    def selected(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Image, CompletedRender]]:
        """Returns the editor's image and its explicitly recorded frame."""
        missing = partial(Fault.of, Reason.ABSENT, context.space_data, member="explicitly opened history render")

        def owned(image: bpy.types.Image) -> Outcome[tuple[bpy.types.Image, CompletedRender]]:
            return RenderHistory.opened(identity, image, PyOpenColorIO.GetCurrentConfig()).bind(lambda found: found.map(lambda frame: (image, frame)).to_result_with(missing))

        return editor_image(context).to_result_with(missing).bind(owned)

    @staticmethod
    def working(frame: CompletedRender, /, *, raw: bool = False, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads saved pixels in current scene-linear space using their captured encoding."""
        return joined(
            lambda pixels, encoding: converted_image(frame.config, PyOpenColorIO.ROLE_SCENE_LINEAR, pixels, source=encoding),
            (frame.source if raw else frame.read)(view=view),
            frame.source_encoding if raw else frame.encoding,
        )

    @staticmethod
    def image(identity: Identity, image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, raw: bool = False) -> Outcome[ImageFile]:
        """Reads scene-linear pixels from either an opened history entry or a regular image."""

        def ordinary() -> Outcome[ImageFile]:
            match image.type, raw:
                case (("RENDER_RESULT" | "COMPOSITING" | "MULTILAYER"), True):
                    return Error(Fault.of(Reason.UNMET, image, member="explicit captured file and pass source"))
                case _:
                    return normalized(image, config)

        return (
            RenderHistory
            .opened(identity, image, config)
            .bind(lambda held: held.map(lambda frame: RenderHistory.working(frame, raw=raw)).default_with(ordinary))
            .map(lambda file: msgspec.structs.replace(file, pixels=rgba(file.pixels)) if raw else file)
        )

    @staticmethod
    def output(identity: Identity, key: ContentHash, config: PyOpenColorIO.Config, layer: Option[str] = NOTHING, *, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads final pixels or an explicitly selected view layer in its native encoding, also supporting entries without stored metadata."""

        def loaded(frame: CompletedRender) -> Outcome[ImageFile]:
            match layer, frame.raw, frame.space:
                case Some(), Some(), _:
                    return frame.source(layer=layer, view=view)
                case _, _, Some() if layer.is_none():
                    return frame.read(view=view)
                case _:
                    return combined(str(frame.file.path), config, layer, view=view)

        return RenderHistory.completed(identity, key, config).bind(loaded)

    @staticmethod
    def source(identity: Identity, key: ContentHash, config: PyOpenColorIO.Config, *, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Returns the captured raw source in its native encoding."""
        return RenderHistory.completed(identity, key, config).bind(lambda frame: frame.source(view=view))

    @staticmethod
    def served(identity: Identity, renders: Renders) -> Renders:
        """Holds renders as the history file's read, returning them."""
        SERVED[identity][RenderHistory.record(identity).path] = renders
        return renders

    @staticmethod
    def held(identity: Identity) -> Outcome[Renders]:
        """Returns the served renders, read from the history file on first use and empty without one."""
        record = RenderHistory.record(identity)
        return option.of_optional(SERVED[identity].get(record.path)).map(Ok).default_with(lambda: record.found().map(lambda found: RenderHistory.served(identity, found.default_with(Renders))))

    def kept(self, identity: Identity, before: Renders, after: Renders, staged: Callable[[ExitStack], Outcome[None]] = lambda _scope: Ok(None)) -> Outcome[None]:
        """Commits and publishes retained renders, then releases dropped files, tiles, and images while accumulating independent failures."""
        live = {entry.value.hex() for entry in after.history.past}
        current = msgspec.structs.replace(
            after,
            notes={stem: note for stem, note in after.notes.items() if stem in live},
            origins={stem: origin for stem, origin in after.origins.items() if stem in live},
            samples={stem: sample for stem, sample in after.samples.items() if stem in live},
        )

        def erased(key: ContentHash) -> Outcome[None]:
            COMPLETED[identity].pop(self.frame(identity, key), None)
            return paired(
                accumulated(map(removed, (self.frame(identity, key), self.snapshot(identity, key).path))),
                PREVIEWS[identity].dropped(key.hex()),
                released(tuple(self.stored.found(identity.manifest.id, content=Some(key)).to_list())),
            ).map(lambda _: None)

        with ExitStack() as rollback:
            match staged(rollback).bind(lambda _: self.record(identity).written(current)):
                case Error() as refused:
                    return refused
                case Ok():
                    rollback.pop_all()
        self.served(identity, current)
        for entry in current.history.past:
            stem = entry.value.hex()
            if (before.origins.get(stem), before.samples.get(stem)) != (current.origins.get(stem), current.samples.get(stem)):
                COMPLETED[identity].pop(self.frame(identity, entry.value), None)
        return paired(self.signal[identity].fired(), accumulated(erased(entry.value) for entry in before.history.past if entry.value.hex() not in live)).map(lambda _: None)

    # --- [STORING]

    def tiled(self, identity: Identity, key: ContentHash, view: DisplayView, config: PyOpenColorIO.Config) -> PreviewJob:
        """Constructs a tile request from a stored frame through the cached OCIO viewing processor."""
        shown = PreviewKey.read(content_hash(RenderHistory, key, view.content_key, config.getCacheID(config.getCurrentContext())))
        return PreviewJob(
            place=(RenderHistory, key),
            key=shown,
            rank=PreviewPriority.SHOWN,
            run=lambda: (
                self
                .output(identity, key, config)
                .bind(lambda file: view.form(config, file.pixels, file.colorspace))
                .bind(lambda found: fitted(found, (shown.side, shown.side)))
                .bind(lambda pixels: PREVIEWS[identity].written(key.hex(), shown, Some(shown.checkered(pixels))))
                .map(lambda _: None)
            ),
        )

    def jobs(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Returns stale tile requests from one history read and one scene view without copying the OCIO config."""
        previews, config = PREVIEWS[identity], PyOpenColorIO.GetCurrentConfig()
        return paired(self.held(identity), rooted(bpy.types.Scene, context).map(viewed)).map(
            lambda pair: tuple(job for entry in pair[0].history.past for job in (self.tiled(identity, entry.value, pair[1], config),) if previews.read(entry.value.hex(), job.key).is_none())
        )

    def recorded(self, identity: Identity, snapshot: Snapshot, moment: datetime.datetime, view: DisplayView, completed: CompletedRender) -> Outcome[Option[str]]:
        """Stores a finished render from its canonical capture digest without re-hashing or re-copying EXRs unnecessarily."""
        raw, config = completed.raw.to_optional(), completed.config
        canonical_path = completed.capture.map(lambda cap: cap.path).default_value(completed.file.path)
        content: Outcome[ContentHash] = completed.capture.map(lambda cap: Ok(cap.digest)).default_with(lambda: completed.file.fingerprint(stable_metadata_key))

        def stored(digest: ContentHash, space: str, renders: Renders, retention: Retention) -> Outcome[None]:
            samples = option.of_optional(completed.sample).to_list()
            key = content_hash(Renders, snapshot, space, raw, *samples, digest)
            added = msgspec.structs.replace(
                renders,
                history=renders.history.add(Dated(moment=moment, value=key), retention),
                origins={**renders.origins, key.hex(): (space, raw)},
                samples={**renders.samples, **{key.hex(): sample for sample in samples}},
            )

            fresh = any(entry.value == key for entry in added.history.past) and all(entry.value != key for entry in renders.history.past)

            def owned(rollback: ExitStack, path: Path) -> None:
                rollback.callback(lambda: identity.telemetry.faulted(removed(path)))

            def staged(rollback: ExitStack) -> Outcome[None]:
                frame, settings = self.frame(identity, key), self.snapshot(identity, key)
                return placed_file(canonical_path, frame).map(lambda _: owned(rollback, frame)).bind(lambda _: settings.written(snapshot)).map(partial(owned, rollback))

            def scheduled() -> Outcome[None]:
                PreviewQueue.invalidate(identity, feed=self.jobs)
                return self.tiled(identity, key, view, config).run() if fresh else Ok(None)

            committed = self.kept(identity, renders, added, staged) if fresh else self.kept(identity, renders, added)
            return committed.bind(lambda _: scheduled())

        retention = RENDER_HISTORY.read(identity).map(lambda held: held.retention)
        space = completed.space.to_result_with(partial(Fault.of, Reason.ABSENT, canonical_path, member="captured output encoding"))
        return joined(stored, content, space, self.held(identity), retention).map(lambda _: NOTHING)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Served renders, the change signal, and the preview collection."""
        return (SERVED, COMPLETED, self.signal, PREVIEWS)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the retention preference, the stored images, the tile feed, and the render read."""
        return (
            RENDER_HISTORY,
            self.stored,
            PreviewFeed(feed=self.jobs),
            ResultRead(
                capture=lambda scene, _config: Snapshot.capture(scene, owned=identity.owns).map(
                    lambda snapshot: partial(self.recorded, identity, snapshot, datetime.datetime.now(datetime.UTC), viewed(scene))
                )
            ),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderHistory", "Renders"]
