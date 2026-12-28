"""Render history store: canonical EXR retention without re-hashing or config copying, preview tiling, and change signaling."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack, nullcontext
import datetime
from functools import partial
from pathlib import Path
from typing import ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import PyOpenColorIO
from rasm.image_data.color.views import viewed
from rasm.image_data.pixels.conversion import normalized

from rasm.addons.lifecycle.callbacks import SceneHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.drawing.overlays import RedrawSignal
from rasm.editors.image_editor.viewers import shown_image
from rasm.editors.previews import PreviewKey, PREVIEWS
from rasm.rasters.color.viewing import converted_image, DisplayView
from rasm.rasters.files.buffers import fitted, rgba
from rasm.rasters.files.images import ImageFile
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import atomic_write, copy_files, RecordFile, remove_file
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.history import Dated, History, Retention
from rasm.records.transactions import commit, remove_on_exit
from rasm.render_sessions.capture.frames import combined_part, CompletedRender, Consume, RenderSource, stable_metadata_key
from rasm.render_sessions.capture.results import displayed_slot, holds_picture, ResultRead
from rasm.render_sessions.execution.slots import RENDER_HISTORY
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue

# --- [TYPES] ----------------------------------------------------------------------------


class Renders(msgspec.Struct, frozen=True, kw_only=True):
    """Stored render hashes newest first under retention, with the note written on each, keyed by its file stem."""

    history: History[ContentHash] = History()
    notes: Mapping[str, str] = msgspec.field(default_factory=dict)
    origins: Mapping[str, tuple[str, RenderSource | None]] = msgspec.field(default_factory=dict)
    samples: Mapping[str, SceneFrame] = msgspec.field(default_factory=dict)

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


RENDERS_DECODER: Final = msgspec.json.Decoder(Renders)
SERVED: Final = Resource[dict[Path, Renders]](made=lambda _identity: nullcontext({}))
COMPLETED: Final = Resource[dict[Path, tuple[str, CompletedRender]]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))
SLOTS: Final = Resource[dict[tuple[int, int], object]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))


class RenderHistory(msgspec.Struct, frozen=True, kw_only=True):
    """Finished renders stored under retention from canonical single-EXR captures without re-hashing, each tiled for the preview collection."""

    key: ClassVar[Identifier] = "history"
    stored: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="stored_render", persistence=Persistence.USED)
    signal: ClassVar[Resource[RedrawSignal]] = Resource[RedrawSignal](made=lambda _identity: nullcontext(RedrawSignal()))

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
        return RecordFile(path=RenderHistory.folder(identity) / f"{key.hex()}.json", decoder=msgspec.json.Decoder(Snapshot))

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
            RenderHistory.stored.tag(identity.manifest.id, image).bind(lambda mark: mark.content).map(lambda key: RenderHistory.completed(identity, key, config).map(Some)).default_value(Ok(NOTHING))
        )

    @staticmethod
    def shown(identity: Identity, context: bpy.types.Context) -> Option[ContentHash]:
        """Returns the stored render the editor shows, opened from the history or produced by the render slot on display."""

        def produced(image: bpy.types.Image) -> Option[ContentHash]:
            slot = context_member(context, bpy.types.SpaceImageEditor).to_option().bind(lambda space: displayed_slot(context.scene, space))
            held = slot.bind(lambda pair: option.of_optional(SLOTS[identity].get((image.session_uid, pair[1].as_pointer()))))
            return held.bind(lambda key: option.of_optional(key if isinstance(key, bytes) else None))

        return shown_image(context.space_data).bind(lambda image: RenderHistory.stored.tag(identity.manifest.id, image).bind(lambda mark: mark.content).or_else_with(lambda: produced(image)))

    @staticmethod
    def displayed(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Image, CompletedRender]]:
        """Returns the editor's image and its stored render for drawing over it. Commands writing or measuring the picture read `selected`."""
        missing = partial(Fault.of, Reason.ABSENT, context.space_data, member="stored render")
        frame = RenderHistory.shown(identity, context).to_result_with(missing).bind(lambda key: RenderHistory.completed(identity, key, PyOpenColorIO.GetCurrentConfig()))
        return combined(shown_image(context.space_data).to_result_with(missing), frame).outcome

    @staticmethod
    def selected(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Image, CompletedRender]]:
        """Returns the editor's image and its stored render, refusing a render slot a viewport render has written over."""

        def confirmed(image: bpy.types.Image, frame: CompletedRender) -> Outcome[tuple[bpy.types.Image, CompletedRender]]:
            slot = context_member(context, bpy.types.SpaceImageEditor).to_option().bind(lambda space: displayed_slot(context.scene, space))
            same = slot.map(lambda pair: holds_picture(pair[0], pair[1].name, frame.file)).default_value(Ok(value=True))
            return same.filter_with(bool, lambda _: Fault.of(Reason.UNMET, image, member="the picture its stored render holds, as a later render replaced it")).map(lambda _: (image, frame))

        return RenderHistory.displayed(identity, context).bind(lambda pair: confirmed(*pair))

    @staticmethod
    def working(frame: CompletedRender, /, *, raw: bool = False, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
        """Reads saved pixels in current scene-linear space using their captured encoding."""
        return combined((frame.source if raw else frame.read)(view=view), frame.source_encoding if raw else frame.encoding).bind(
            lambda pixels, encoding: converted_image(frame.config, PyOpenColorIO.ROLE_SCENE_LINEAR, pixels, source=encoding)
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
                    return combined_part(frame.file, config, layer=layer, view=view)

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
            slots = SLOTS[identity]
            slots.update({slot: object() for slot, held in slots.items() if held == key})
            return combined(
                accumulated(map(remove_file, (self.frame(identity, key), self.snapshot(identity, key).path))),
                PREVIEWS[identity].dropped(key.hex()),
                remove_ids(tuple(self.stored.find(identity.manifest.id, content=Some(key)).to_list())),
            ).map(lambda *_: None)

        def published(_: Path) -> Outcome[None]:
            cache = COMPLETED[identity]
            self.served(identity, current)
            stale = (
                self.frame(identity, entry.value)
                for entry in current.history.past
                for stem in (entry.value.hex(),)
                if (before.origins.get(stem), before.samples.get(stem)) != (current.origins.get(stem), current.samples.get(stem))
            )
            for path in stale:
                cache.pop(path, None)
            return combined(self.signal[identity].fired(), accumulated(erased(entry.value) for entry in before.history.past if entry.value.hex() not in live)).map(lambda *_: None)

        with ExitStack() as rollback:
            written = commit(staged(rollback).bind(lambda _: self.record(identity).written(current)), rollback)
        return written.bind(published)

    # --- [RECORDING]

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
        return combined(self.held(identity), context_member(context, bpy.types.Scene).map(viewed)).outcome.map(
            lambda pair: tuple(job for entry in pair[0].history.past for job in (self.tiled(identity, entry.value, pair[1], config),) if previews.read(entry.value.hex(), job.key).is_none())
        )

    def recorded(self, identity: Identity, snapshot: Snapshot, moment: datetime.datetime, view: DisplayView, completed: CompletedRender) -> Outcome[ContentHash]:
        """Stores a finished render and returns its key. Renders finishing close together each keep an entry."""
        raw, config = completed.raw.to_optional(), completed.config
        canonical_path = completed.capture.map(lambda cap: cap.path).default_value(completed.file.path)
        content: Outcome[ContentHash] = completed.capture.map(lambda cap: Ok(cap.digest)).default_with(lambda: completed.file.fingerprint(stable_metadata_key))

        def stored(digest: ContentHash, space: str, renders: Renders, retention: Retention) -> Outcome[ContentHash]:
            samples = option.of_optional(completed.sample).to_list()
            key = content_hash(Renders, snapshot, space, raw, *samples, digest)
            added = msgspec.structs.replace(
                renders,
                history=renders.history.add(Dated(moment=moment, value=key), retention),
                origins={**renders.origins, key.hex(): (space, raw)},
                samples={**renders.samples, **{key.hex(): sample for sample in samples}},
            )

            fresh = any(entry.value == key for entry in added.history.past) and all(entry.value != key for entry in renders.history.past)

            def staged(rollback: ExitStack) -> Outcome[None]:
                frame, settings = self.frame(identity, key), self.snapshot(identity, key)
                remove = identity.telemetry.reported(remove_file)
                return (
                    remove_on_exit(rollback, remove, placed_file(canonical_path, frame).map(lambda _: frame))
                    .bind(lambda _: remove_on_exit(rollback, remove, settings.written(snapshot)))
                    .map(lambda _: None)
                )

            def scheduled() -> Outcome[None]:
                PreviewQueue.invalidate(identity, feed=self.jobs)
                return self.tiled(identity, key, view, config).run() if fresh else Ok(None)

            committed = self.kept(identity, renders, added, staged) if fresh else self.kept(identity, renders, added)
            return committed.bind(lambda _: scheduled()).map(lambda _: key)

        retention = RENDER_HISTORY.read(identity).map(lambda held: msgspec.structs.replace(held.retention, interval=datetime.timedelta()))
        space = completed.space.to_result_with(partial(Fault.of, Reason.ABSENT, canonical_path, member="captured output encoding"))
        return combined(content, space, self.held(identity), retention).bind(stored)

    def captured(self, identity: Identity, scene: bpy.types.Scene, _config: PyOpenColorIO.Config) -> Outcome[Consume]:
        """Prepares the settings a finished render is stored with, and links its slot unless another render starts there first."""
        links, slot = SLOTS[identity], slot_key(scene)
        token = slot.map(lambda key: links.setdefault(key, object())).to_optional()
        moment, view = datetime.datetime.now(datetime.UTC), viewed(scene)

        def linked(renders: Renders, key: ContentHash) -> Option[str]:
            if any(entry.value == key for entry in renders.history.past):
                links.update((held, key) for held in slot.to_list() if links.get(held) == token)
            return NOTHING

        def consumed(snapshot: Snapshot, completed: CompletedRender) -> Outcome[Option[str]]:
            return self.recorded(identity, snapshot, moment, view, completed).bind(lambda key: self.held(identity).map(lambda renders: linked(renders, key)))

        return Snapshot.capture(scene, owned=identity.owns).map(lambda snapshot: partial(consumed, snapshot))

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Served renders, the slots they came from, the change signal, and the preview collection."""
        return (SERVED, COMPLETED, SLOTS, self.signal, PREVIEWS)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the retention preference, the stored images, the tile feed, the render read, and the release of a slot a render writes over."""

        def replaced(scene: bpy.types.Scene) -> Outcome[None]:
            links = SLOTS[identity]
            for image in option.of_optional(scene.render_image).to_list():
                live = {(image.session_uid, slot.as_pointer()) for slot in image.render_slots}
                seq.iter(links.__delitem__)(tuple(key for key in links if key[0] == image.session_uid and key not in live))
            links.update((key, object()) for key in slot_key(scene).to_list())
            return Ok(None)

        return (RENDER_HISTORY, SceneHandler(handlers=bpy.app.handlers.render_pre, body=replaced), self.stored, PreviewFeed(feed=self.jobs), ResultRead(capture=partial(self.captured, identity)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def slot_key(scene: bpy.types.Scene, /) -> Option[tuple[int, int]]:
    """Addresses the scene's active render slot while the slot exists."""
    return option.of_optional(scene.render_image).bind(lambda image: option.of_optional(image.render_slots.active).map(lambda slot: (image.session_uid, slot.as_pointer())))


def placed_file(source: Path, destination: Path) -> Outcome[None]:
    """Stores the render through an atomic hard link or copy."""
    return atomic_write(destination, lambda stage: catch(stage.hardlink_to, exception=OSError)(source).map(lambda _: ()).or_else_with(lambda _: copy_files(((source, stage),)))).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderHistory", "Renders"]
