"""Finished renders of a file, the slots that hold them, and who finishes and reads them."""

from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass, field
from enum import auto, Enum
from functools import partial, reduce
from itertools import count
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import current_thread, main_thread
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.scheduler import CapturedContext
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.areas import AreaQuery
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.structs import context_member
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import ContentHash
from rasm.render.capture.files import consume_capture, rewrite_exr, save_canonical, save_render, write_codes_file
from rasm.render.capture.frames import CompletedRender, Consume, FrameCapture, picture_hash, source_file
from rasm.render.capture.slots import active_slot, selected, shown_slot, slot_picture, slots_of
from rasm.render.execution.render import rendering
from rasm.render.files.written import native_files, node_files, Written
from rasm.render.formats import EXR, OutputFormat
from rasm.render.paths.templates import path_version
from rasm.render.resolution.overscan import base_framing
from rasm.render.resolution.regions import Framing
from rasm.render_jobs.outputs import Output

# --- [TYPES] ----------------------------------------------------------------------------


class Queued(Enum):
    """Renders of a queue worker that a reader receives too."""

    NONE = auto()
    STILLS = auto()
    FRAMES = auto()


class ResultRead(msgspec.Struct, frozen=True, kw_only=True):
    """Reader of finished renders.

    `capture` is called with the scene still at its frame and answers what takes the picture once it is saved. `codes` asks for the integer file the render wrote too.
    `queued` also hands over what a queue worker renders, before the frame is reported finished.
    """

    capture: Callable[[bpy.types.Scene, PyOpenColorIO.Config], Outcome[Consume]]
    codes: bool = False
    queued: Queued = Queued.NONE

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the renders it reads."""
        return (RENDERS,)

    def declarations(self, addon: Addon) -> AbstractContextManager[Declarations]:
        """Subscribes the consumer for the lifetime of its registration."""
        return _registered(RENDERS[addon].readers, self)


class Finish(msgspec.Struct, frozen=True, kw_only=True):
    """Finishing operation and written storage classes it consumes."""

    run: Callable[[bpy.types.Scene, Written, Addon], Outcome[None]]
    outputs: frozenset[Output] = frozenset(Output)
    formats: frozenset[str] | None = None
    depths: frozenset[Depth] = frozenset(Depth)

    def accepts(self, file: Written) -> bool:
        """Matches the file's output kind, channel depth, and optional format restriction."""
        return file.output in self.outputs and file.depth in self.depths and (self.formats is None or file.format.file_format in self.formats)


class Finishing(msgspec.Struct, frozen=True, kw_only=True):
    """Finishes scene output files and labeled compositor files in declaration order."""

    rows: tuple[Finish, ...]

    def windowed(self, scene: bpy.types.Scene, files: tuple[Written, ...], addon: Addon) -> Outcome[None]:
        """Applies each matching operation in order under the original camera display window."""

        def finished(base: Option[Framing]) -> Outcome[None]:
            display = base.map(lambda held: held.bounds[1])
            displayed = (msgspec.structs.replace(file, display=display) for file in files)
            return accumulated(reduce(lambda done, row: done.bind(lambda _: row.run(scene, file, addon)), (row for row in self.rows if row.accepts(file)), Ok(None)) for file in displayed).map(
                lambda _: None
            )

        return base_framing(scene, addon.manifest.id).map(option.of_optional).bind(finished) if files else Ok(None)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the renders it finishes."""
        return (RENDERS,)

    def declarations(self, addon: Addon) -> AbstractContextManager[Declarations]:
        """Attaches finishing operations for the lifetime of their registration."""
        return _registered(RENDERS[addon].finishers, self)


class _Request(msgspec.Struct, frozen=True, kw_only=True):
    layer: str | None = None
    queued: Queued | None = None
    origin: CapturedContext | None = None
    publish: Callable[[tuple[Written, ...]], Outcome[tuple[Written, ...]]] | None = None

    def reaches(self, reader: ResultRead, /) -> bool:
        return self.queued is None or reader.queued is Queued.FRAMES or reader.queued is self.queued is Queued.STILLS


@dataclass(slots=True, kw_only=True, eq=False)
class Renders:
    """Finished renders of the open file, numbered as they come, the slot each is in, and what finishes and reads them.

    A slot is known by its address, as every render moves the names Blender gives. An address leaves with its slot.

    Attributes:
        addon: Add-on whose finishers and readers take the renders.
        defer: Runs a step once Blender is free again, in an editor or the one open then, and closes its scope after.
        private: Session ids of scenes whose renders are a step of another picture, which nothing reads.
        readers: Readers of each picture, in the order they registered.
        finishers: Operations on the files of each frame, in the order they registered.
    """

    addon: Addon
    defer: Callable[[Callable[[], Outcome[Option[str]]], ExitStack, CapturedContext | None], None]
    private: set[int] = field(default_factory=set)
    readers: list[ResultRead] = field(default_factory=list)
    finishers: list[Finishing] = field(default_factory=list)
    _fresh: Iterator[int] = field(default_factory=partial(count, 1), init=False)
    _started: dict[int, int] = field(default_factory=dict, init=False)
    _numbers: dict[int, int | None] = field(default_factory=dict, init=False)
    _captures: dict[int, FrameCapture] = field(default_factory=dict, init=False)
    _pictures: dict[int, ContentHash] = field(default_factory=dict, init=False)

    # --- [SLOTS]

    @property
    def held(self) -> frozenset[int]:
        """Numbers of the captured renders some slot still holds."""
        return frozenset(number for number in self._live().values() if number is not None)

    def number(self, slot: bpy.types.RenderSlot, /) -> int | None:
        """Returns the number of the captured render a slot holds, `None` for a picture nobody captured."""
        return self._live().get(slot.as_pointer())

    def shown(self, scene: bpy.types.Scene | None, space: bpy.types.SpaceImageEditor, /) -> int | None:
        """Returns the number of the captured render an Image Editor or Render Viewer shows, `None` for a picture nobody captured.

        A snapshot of the last render is a copy in a slot of its own. Its pixels are read once, after this draw, and the editors draw again once it has its number.
        """
        match shown_slot(scene, space).filter(lambda shown: not shown[1].is_animation and shown[1].has_result):
            case Some((owner, slot)):
                numbers, address = self._live(), slot.as_pointer()
                if slot.is_snapshot and address not in numbers:
                    self._numbers[address] = None
                    self.defer(partial(self._identified, IdReference.of(owner), address), ExitStack(), None)
                return numbers.get(address)
            case _:
                return None

    @contextmanager
    def read(self, number: int, /) -> Generator[Outcome[CompletedRender]]:
        """Opens a captured render again from its slot, with the facts it was captured with. Its file goes with the scope, and no reader is called."""
        address = next((place for place, known in self._live().items() if known == number), None)

        def saved(capture: FrameCapture, place: int, folder: Path) -> Outcome[CompletedRender]:
            def opened(scene: bpy.types.Scene) -> Outcome[Multilayer]:
                with selected(scene, place) as shown:
                    return shown.bind(lambda _: save_canonical(scene.render.image_settings, partial(save_render, scene), folder / "render.exr", ())).bind(Multilayer.read)

            def completed(file: Multilayer) -> Outcome[CompletedRender]:
                return option.of_optional(self._pictures.get(number)).map(Ok).default_with(lambda: picture_hash(file, capture.finished_layer(file))).map(partial(capture.completed, file))

            return capture.scene.resolve().bind(opened).bind(completed)

        match self._captures.get(number), address:
            case FrameCapture() as capture, int(place):
                with ExitStack() as scope:
                    folder = catch(lambda: scope.enter_context(TemporaryDirectory(dir=bpy.app.tempdir)), exception=OSError)()
                    yield folder.map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).map(Path).bind(partial(saved, capture, place))
            case _:
                yield Error(Fault.of(Reason.ABSENT, self.addon, number, member="a render slot holding that render"))

    def _live(self) -> Mapping[int, int | None]:
        """Returns the number at each slot address, after forgetting slots Blender removed or emptied and the renders only they held."""
        filled = {slot.as_pointer() for scene in bpy.data.scenes for slot in slots_of(scene) if not slot.is_animation and slot.has_result}
        self._numbers = {address: number for address, number in self._numbers.items() if address in filled}
        kept = frozenset(self._numbers.values())
        self._captures = {number: capture for number, capture in self._captures.items() if number in kept}
        self._pictures = {number: picture for number, picture in self._pictures.items() if number in kept}
        return self._numbers

    def _identified(self, handle: IdReference[bpy.types.Scene], address: int, /) -> Outcome[Option[str]]:
        def named(picture: ContentHash) -> Option[str]:
            self._numbers[address] = max((number for number, known in self._pictures.items() if known == picture), default=None)
            AreaQuery(space=bpy.types.SpaceImageEditor).redraw()
            return NOTHING

        return handle.resolve().bind(lambda scene: slot_picture(scene, address)).map(named)

    # --- [DELIVERY]

    def hidden(self, scene: bpy.types.Scene, /) -> AbstractContextManager[None]:
        """Keeps a scene private for the scope, so nothing finishes or reads what it renders."""
        return listed(self.private, scene)

    def delivery(
        self, scene: bpy.types.Scene, /, *, layers: tuple[str, ...] | None = None, queued: Queued | None = None, publish: Callable[[tuple[Written, ...]], Outcome[tuple[Written, ...]]] | None = None
    ) -> Callable[[int, tuple[Written, ...]], Outcome[None]]:
        """Finishes the files of each frame of a `render` call and hands its picture to every reader.

        Args:
            scene: Scene the call renders.
            layers: View layers the call renders.
            queued: Which readers of queued renders take the frames, `None` for a render someone started here, which every reader takes.
            publish: Puts the finished files where they belong before a reader sees them.

        Returns:
            What the call takes as `finished`. Readers start after the call, in the editor it came from. Those of a queued render are done before the next frame, and what they refuse comes back.
        """
        request = _Request(layer=layers[0] if layers is not None and len(layers) == 1 else None, queued=queued, origin=self.addon.scheduler.captured(), publish=publish)
        return lambda _frame, files: self._delivered(scene, files, request)

    def read_active(self, scene: bpy.types.Scene, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None, /) -> Outcome[None]:
        """Hands the picture in the slot a scene shows to every reader, for a render that called no handler, such as one of a 3D View.

        Args:
            scene: Scene whose slot it is in.
            effects: Compositor effects it went through, `None` when nobody knows.

        Returns:
            Nothing, or the faults of reading the slot.
        """
        return active_slot(scene).map(lambda slot: self._observed(scene, slot.as_pointer(), effects)).default_value(Ok(None))

    def finishes_animation(self, scene: bpy.types.Scene, /) -> Outcome[bool]:
        """Reports whether a file an animation writes needs a registered finisher."""
        settings, rows = scene.render, tuple(finish for row in self.finishers for finish in row.rows)
        native = native_files(scene, animation=True) if settings.save_output and not settings.is_movie_format else Ok(())
        return combined(native, node_files(scene, self.addon.manifest.id, animation=True)).map(lambda own, routed: any(finish.accepts(file) for file in (*own, *routed) for finish in rows))

    def _finished(self, scene: bpy.types.Scene, files: tuple[Written, ...], /) -> Outcome[None]:
        return reduce(lambda done, row: done.bind(lambda _: row.windowed(scene, files, self.addon)), self.finishers, Ok(None))

    def _delivered(self, scene: bpy.types.Scene, files: tuple[Written, ...], request: _Request, /) -> Outcome[None]:
        if scene.session_uid in self.private:
            return Ok(None)
        placed = self._finished(scene, files).bind(lambda _: Ok(files) if request.publish is None else request.publish(files))
        finished, kept = placed.map(lambda _: None), placed.default_value(files)
        read = active_slot(scene).map(lambda slot: self._captured(scene, slot.as_pointer(), render_effects(scene), request, kept, finished)).default_value(Ok(None))
        return combined(finished, read).map(lambda *_: None)

    def _captured(
        self, scene: bpy.types.Scene, slot: int, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None, request: _Request, files: tuple[Written, ...], finished: Outcome[None], /
    ) -> Outcome[None]:
        if not _steady():
            return Error(Fault.of(Reason.UNMET, scene, member="native interface lock for automatic render capture"))

        config = PyOpenColorIO.GetCurrentConfig()
        prepared = tuple((row.codes, row.capture(scene, config)) for row in self.readers if request.reaches(row))
        if not prepared:
            return Ok(None)

        def numbered(copied: Option[str]) -> Outcome[FrameCapture]:
            self._numbers[slot] = number = next(self._fresh)
            source, version = copied.default_value(bpy.data.filepath), path_version(self.addon, scene)
            return FrameCapture.of(scene, config, number=number, blend_file=source, version=version, effects=effects, layer=request.layer)

        settings = scene.render.image_settings
        wants_codes = any(codes and consumer.is_ok() for codes, consumer in prepared) and OutputFormat.stored(settings).depth in {Depth.UINT8, Depth.UINT16}
        preview = tuple(file for file in files if file.output is Output.PREVIEW)

        def saved(frame: FrameCapture, temporary: TemporaryDirectory[str]) -> Outcome[None]:
            self._captures[frame.number] = frame
            with ExitStack() as scope:
                folder, save = Path(scope.enter_context(temporary)), partial(save_render, scene)
                codes = finished.bind(lambda _: write_codes_file(scene, folder, save, partial(self._finished, scene), preview)) if wants_codes else Ok(None)
                exr = save_canonical(settings, save, folder / "render.exr", preview)
                consume = partial(consume_capture, frame, tuple(consumer for _, consumer in prepared), self._pictures.__setitem__, codes, files, exr)
                if request.queued is not None:
                    return consume().map(lambda _: None)
                self.defer(consume, scope.pop_all(), request.origin)
                return Ok(None)

        directory = catch(lambda: TemporaryDirectory(dir=bpy.app.tempdir), exception=OSError)
        captured = source_file(self.addon.manifest.id).read(scene).bind(numbered)
        return captured.bind(lambda frame: directory().map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).bind(partial(saved, frame)))

    # --- [OTHER RENDERS]

    @contextmanager
    def listening(self) -> Generator[Self]:
        """Reads what Blender itself or another add-on renders for the scope."""
        hooks = ((bpy.app.handlers.render_pre, self._begun), (bpy.app.handlers.render_complete, self._ended))
        with ExitStack() as scope:
            seq.iter(lambda hook: self.addon.log.faults(scope.enter_context(hook)))(Handler(handlers, body).held(self.addon) for handlers, body in hooks)
            yield self

    def renewed(self) -> Self:
        """Forgets the slots and renders of the file that was open."""
        self._started.clear()
        self._numbers.clear()
        self._captures.clear()
        self._pictures.clear()
        return self

    def _heard(self, scene: bpy.types.Scene, /) -> bool:
        return bool(self.readers) and scene.session_uid not in self.private and not rendering(scene)

    def _observed(self, scene: bpy.types.Scene, slot: int, effects: tuple[bpy.types.SceneCompositorEffect, ...] | None, /) -> Outcome[None]:
        """Reads the picture in a slot, leaving out one removed since it was rendered."""
        if not self._heard(scene):
            return Ok(None)
        with selected(scene, slot) as shown:
            return self._captured(scene, slot, effects, _Request(), (), Ok(None)) if shown.is_ok() else Ok(None)

    def _begun(self, scene: bpy.types.Scene, /) -> Outcome[None]:
        if self._heard(scene):
            self._started.update((scene.session_uid, slot.as_pointer()) for slot in active_slot(scene).to_list())
        return Ok(None)

    def _ended(self, scene: bpy.types.Scene, /) -> Outcome[None]:
        def later(handle: IdReference[bpy.types.Scene], slot: int) -> Outcome[Option[str]]:
            return handle.resolve().bind(lambda live: self._observed(live, slot, render_effects(live))).map(lambda _: NOTHING)

        match self._started.pop(scene.session_uid, None):
            case int(slot) if _steady():
                return self._observed(scene, slot, render_effects(scene))
            case int(slot):
                self.defer(partial(later, IdReference.of(scene), slot), ExitStack(), None)
            case None:
                pass
        return Ok(None)


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _registered[T](rows: list[T], row: T) -> Generator[Declarations]:
    rows.append(row)
    try:
        yield ()
    finally:
        rows.remove(row)


@contextmanager
def listed(scenes: set[int], scene: bpy.types.Scene, /) -> Generator[None]:
    """Keeps a scene in a set for the scope, leaving one an outer scope already keeps there."""
    key = scene.session_uid
    outer = key in scenes
    scenes.add(key)
    try:
        yield
    finally:
        if not outer:
            scenes.discard(key)


def render_effects(scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
    """Returns the compositor effects a render of the scene goes through, in order."""
    return tuple(entry for entry in scene.compositor_effects if entry.enable_for_render) if scene.render.use_compositing else ()


def _steady() -> bool:
    """Whether nobody can edit a scene while it is read: on Blender's main thread, or under a render that locks the interface."""
    return current_thread() is main_thread() or context_member(bpy.context, bpy.types.WindowManager).to_option().filter(lambda manager: manager.is_interface_locked).is_some()


@contextmanager
def _renders(addon: Addon) -> Generator[Renders]:
    def run(step: Callable[[], Outcome[Option[str]]], scope: ExitStack, _origin: CapturedContext | None, /) -> Outcome[Option[str]]:
        with scope:
            return step()

    def abandoned(_step: Callable[[], Outcome[Option[str]]], scope: ExitStack, _origin: CapturedContext | None, /) -> None:
        scope.close()

    with addon.scheduler.deferred(run, abandon=abandoned, captured=lambda _step, _scope, origin: origin) as defer, Renders(addon=addon, defer=defer).listening() as renders:
        yield renders


# --- [COMPOSITION] ----------------------------------------------------------------------

RENDERS: Final = Resource[Renders](made=_renders, renewed=Renders.renewed)

rewrite: Final = Finish(run=rewrite_exr, formats=EXR, depths=frozenset({Depth.HALF, Depth.FLOAT}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDERS", "Finish", "Finishing", "Queued", "ResultRead", "rewrite"]
