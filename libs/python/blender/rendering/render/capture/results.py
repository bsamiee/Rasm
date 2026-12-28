"""Finished renders of a file, the slots that hold them, and who finishes and reads them."""

from collections import Counter
from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass, field
from enum import auto, Enum
from functools import partial, reduce
from itertools import count
from pathlib import Path
from shutil import copyfile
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
from rasm.render.capture.frames import CompletedRender, FrameCapture, picture_hash, RenderOrigin, source_file
from rasm.render.capture.slots import active_slot, save_lossless, save_render, selected, shown_slot, slot_picture, slots_of
from rasm.render.execution.render import private_scenes, rendering
from rasm.render.execution.replay import own_settings
from rasm.render.files.written import frame_files, Written
from rasm.render.formats import EXR, OutputFormat
from rasm.render.paths.templates import path_version
from rasm.render.resolution.framing import base_framing, Framing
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

    capture: Callable[[bpy.types.Scene, PyOpenColorIO.Config], Outcome[Callable[[CompletedRender], Outcome[None]]]]
    codes: bool = False
    queued: Queued = Queued.NONE

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the renders it reads."""
        return (RENDERS,)

    def declarations(self, addon: Addon) -> AbstractContextManager[Declarations]:
        """Hands it the renders for as long as it is registered."""
        return _registered(RENDERS[addon].readers, self)


class Finish(msgspec.Struct, frozen=True, kw_only=True):
    """Change to each file a render wrote, of the kinds, depths and formats it takes, before anyone reads it.

    A file goes through the finishes in the order they registered, `file.display` naming the window of the camera without overscan.
    """

    run: Callable[[bpy.types.Scene, Written, Addon], Outcome[None]]
    outputs: frozenset[Output] = frozenset(Output)
    formats: frozenset[str] | None = None
    depths: frozenset[Depth] = frozenset(Depth)

    def accepts(self, file: Written) -> bool:
        """Whether the file is of a kind, depth and format it takes."""
        return file.output in self.outputs and file.depth in self.depths and (self.formats is None or file.format.file_format in self.formats)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the renders it finishes."""
        return (RENDERS,)

    def declarations(self, addon: Addon) -> AbstractContextManager[Declarations]:
        """Finishes the files for as long as it is registered."""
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
        readers: Readers of each picture, in the order they registered.
        finishers: Changes to the files of each frame, in the order they registered.
    """

    addon: Addon
    defer: Callable[[Callable[[], Outcome[None]], ExitStack, CapturedContext | None], None]
    readers: list[ResultRead] = field(default_factory=list)
    finishers: list[Finish] = field(default_factory=list)
    _fresh: Iterator[int] = field(default_factory=partial(count, 1), init=False)
    _started: dict[int, int] = field(default_factory=dict, init=False)
    _numbers: dict[int, int | None] = field(default_factory=dict, init=False)
    _captures: dict[int, FrameCapture] = field(default_factory=dict, init=False)
    _pictures: dict[int, ContentHash] = field(default_factory=dict, init=False)

    # --- [SLOTS]

    @property
    def held(self) -> Mapping[int, RenderOrigin]:
        """What made each captured render some slot still holds, by its number."""
        self._live()
        return {number: capture.origin for number, capture in self._captures.items()}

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
                    return shown.bind(lambda _: save_lossless(scene, folder / "render.exr")).bind(Multilayer.read)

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

    def _identified(self, handle: IdReference[bpy.types.Scene], address: int, /) -> Outcome[None]:
        def named(picture: ContentHash) -> None:
            self._numbers[address] = max((number for number, known in self._pictures.items() if known == picture), default=None)
            AreaQuery(space=bpy.types.SpaceImageEditor).redraw()

        return handle.resolve().bind(lambda scene: slot_picture(scene, address)).map(named)

    # --- [DELIVERY]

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
        """Whether a registered finish takes a file an animation writes."""
        return frame_files(scene, self.addon.manifest.id, animation=True).map(lambda files: any(finish.accepts(file) for file in files for finish in self.finishers))

    def _finished(self, scene: bpy.types.Scene, files: tuple[Written, ...], /) -> Outcome[None]:
        def finished(file: Written) -> Outcome[None]:
            return reduce(lambda done, finish: done.bind(lambda _: finish.run(scene, file, self.addon)), (finish for finish in self.finishers if finish.accepts(file)), Ok(None))

        def displayed(framing: Framing | None) -> Outcome[None]:
            display = option.of_optional(framing).map(lambda held: held.bounds[1])
            return accumulated(finished(msgspec.structs.replace(file, display=display)) for file in files).map(lambda _: None)

        return base_framing(scene, self.addon.manifest.id).bind(displayed) if files and self.finishers else Ok(None)

    def _delivered(self, scene: bpy.types.Scene, files: tuple[Written, ...], request: _Request, /) -> Outcome[None]:
        if scene.session_uid in private_scenes():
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
            origin = RenderOrigin.of(scene, blend_file=copied.to_optional(), engine=str(own_settings(scene).get("render.engine", scene.render.engine)), version=path_version(self.addon, scene))
            return FrameCapture.of(scene, config, number=number, origin=origin, effects=effects, layer=request.layer)

        settings = scene.render.image_settings
        wants_codes = any(codes and reader.is_ok() for codes, reader in prepared) and OutputFormat.stored(settings).depth in {Depth.UINT8, Depth.UINT16}
        preview = tuple(file for file in files if file.output is Output.PREVIEW)

        def saved(frame: FrameCapture, temporary: TemporaryDirectory[str]) -> Outcome[None]:
            self._captures[frame.number] = frame
            with ExitStack() as scope:
                folder = Path(scope.enter_context(temporary))
                codes = finished.bind(lambda _: _codes_file(scene, folder, preview, partial(self._finished, scene))) if wants_codes else Ok(None)
                exr = _lossless_file(scene, folder / "render.exr", preview)

                def handed(file: Multilayer, picture: ContentHash) -> Outcome[None]:
                    self._pictures[frame.number] = picture
                    completed = frame.completed(file, picture, codes=codes, written=files)
                    return accumulated(reader.bind(lambda take: take(completed)) for _, reader in prepared).map(lambda _: None)

                def read() -> Outcome[None]:
                    return exr.bind(Multilayer.read).bind(lambda file: picture_hash(file, frame.finished_layer(file)).bind(partial(handed, file)))

                if request.queued is not None:
                    return read()
                self.defer(read, scope.pop_all(), request.origin)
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
        return bool(self.readers) and scene.session_uid not in private_scenes() and not rendering(scene)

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
        def later(handle: IdReference[bpy.types.Scene], slot: int) -> Outcome[None]:
            return handle.resolve().bind(lambda live: self._observed(live, slot, render_effects(live)))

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


def render_effects(scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
    """Returns the compositor effects a render of the scene goes through, in order."""
    return tuple(entry for entry in scene.compositor_effects if entry.enable_for_render) if scene.render.use_compositing else ()


def _steady() -> bool:
    """Whether nobody can edit a scene while it is read: on Blender's main thread, or under a render that locks the interface."""
    return current_thread() is main_thread() or context_member(bpy.context, bpy.types.WindowManager).to_option().filter(lambda manager: manager.is_interface_locked).is_some()


# --- [FILES]


def _copied(file: Written, path: Path, /) -> Outcome[Path]:
    return catch(copyfile, exception=OSError)(file.path, path).map_error(partial(Fault.of, Reason.UNREADABLE, file.path)).map(lambda _: path)


def _codes_file(scene: bpy.types.Scene, folder: Path, files: tuple[Written, ...], finish: Callable[[tuple[Written, ...]], Outcome[None]], /) -> Outcome[Path | None]:
    """Returns the integer file a frame was written to, or writes one in the scene's format, `None` for a movie."""
    render = scene.render
    match files:
        case (file,):
            return _copied(file, folder / f"codes{Path(file.path).suffix}")
        case (_, _, *_):
            return Error(Fault.of(Reason.UNMET, scene, tuple(file.view for file in files), member="one written file for all camera views"))
        case _ if render.is_movie_format:
            return Ok(None)
        case _ if render.use_multiview and render.image_settings.views_format == "INDIVIDUAL":
            return Error(Fault.of(Reason.UNMET, scene, member="one written file for all camera views"))
        case _:
            return save_render(scene, folder / f"preview{render.file_extension}").bind(lambda path: finish(Written.scene(scene, ((path, NOTHING),))).map(lambda _: path))


def _lossless_file(scene: bpy.types.Scene, path: Path, files: tuple[Written, ...], /) -> Outcome[Path]:
    """Copies the file a frame was written to where that holds every pixel as it is, or saves the slot."""
    match files:
        case (file,) if (
            file.format.layered
            and file.depth is Depth.FLOAT
            and file.format.values.items() >= {"exr_codec": "ZIP", "use_exr_interleave": False, "color_management": "FOLLOW_SCENE"}.items()
            and file.view.is_none()
            and Path(file.path).is_file()
        ):
            return _copied(file, path)
        case _:
            return save_lossless(scene, path)


def _renamed(_scene: bpy.types.Scene, file: Written, _addon: Addon, /) -> Outcome[None]:
    """Gives the channels of an EXR the names and precision their File Output items ask for."""

    def channels(names: tuple[str, ...]) -> tuple[str, ...]:
        layers = tuple(name.rpartition(".")[0] for name in names)
        counts = Counter(layers)
        return tuple(
            file.passes
            .try_find(layer)
            .bind(lambda source: option.of_optional(file.channels.get(source)))
            .filter(lambda _: counts[layer] == 1)
            .map(lambda channel: f"{layer}.{channel}" if layer else channel)
            .default_value(name)
            for name, layer in zip(names, layers, strict=True)
        )

    return Multilayer.rewritten(Path(file.path), file.display.to_optional(), channels).map(lambda _: None)


@contextmanager
def _renders(addon: Addon) -> Generator[Renders]:
    def run(step: Callable[[], Outcome[None]], scope: ExitStack, _origin: CapturedContext | None, /) -> Outcome[Option[str]]:
        with scope:
            return step().map(lambda _: NOTHING)

    def abandoned(_step: Callable[[], Outcome[None]], scope: ExitStack, _origin: CapturedContext | None, /) -> None:
        scope.close()

    with addon.scheduler.deferred(run, abandon=abandoned, captured=lambda _step, _scope, origin: origin) as defer, Renders(addon=addon, defer=defer).listening() as renders:
        yield renders


# --- [COMPOSITION] ----------------------------------------------------------------------

RENDERS: Final = Resource[Renders](made=_renders, renewed=Renders.renewed)

rewrite: Final = Finish(run=_renamed, formats=EXR, depths=frozenset({Depth.HALF, Depth.FLOAT}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDERS", "Finish", "Queued", "ResultRead", "rewrite"]
