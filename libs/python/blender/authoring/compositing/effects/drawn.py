"""Effects whose picture the native library draws on a Mac: a strip of film that burns, a picture torn along the motion of a clip, and a halftone that follows the folds it shows."""

from abc import abstractmethod
from bisect import bisect_right
from collections.abc import Callable, Generator, Mapping
from enum import auto
from functools import cache, partial
from itertools import pairwise
from math import inf, log2, radians
from pathlib import Path, PurePosixPath
from typing import Annotated, ClassVar, Final, override, Self

import bpy
from expression import Error, identity, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.bindings.metal import Queue, Texture
from rasm.compositing.effects.declaration import CompositorEffect, EffectScale, Mix, Prepared, Stage, StagedEffect, Stateful
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.effects.halftone import HalftoneInks
from rasm.compositing.operations.coordinates import dimensions, PixelGrid, uv_mapped
from rasm.compositing.operations.motion import rate
from rasm.compositing.panels.fields import FilePath
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.values import Expr, Input, math
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.settings.images import FileImage, image_texture, ImageFrames
from rasm.rasters.files.buffers import applied, located, pixels, reduced, srgb_curve
from rasm.rasters.files.clips import Clip
from rasm.rasters.files.images import emitted, opened, read_pixels, Subimage
from rasm.rasters.frames import Raster
from rasm.rasters.sampling.noise import Seed
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.render.execution.render import private_scenes
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.operations import Operation, Result, Stream

# --- [VALUES] ---------------------------------------------------------------------------

_HEADER: Final = "drawn"
_FOOTAGE: Final = {"contrast": 0.004, "outlier": 0.12, "reach": 0.12, "tolerance": 0.5, "relative": 0.02, "cut": 0.25, "steps": 3}
_TURNS: Final = {"black": 0.0, "cyan": radians(-30.0), "magenta": radians(30.0), "yellow": radians(-45.0)}
_EVERY_FRAME: Final = ImageFrames(frame_start=0, frame_duration=Descriptor.of(bpy.types.ImageUser, "frame_duration", bpy.types.IntProperty).prop.hard_max, frame_offset=-1)
_DISPLAY_DATA: Final = ImageSettings(colorspace=PyOpenColorIO.ROLE_DATA, alpha_mode="PREMUL", source="SEQUENCE", awaited=True)

# --- [TYPES] ----------------------------------------------------------------------------

# --- [FRAMES]


class Drawing(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Operation that draws one frame, and what turns its first output into premultiplied display color."""

    operation: Operation
    finished: Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]] = identity


class _Source(msgspec.Struct, frozen=True, kw_only=True):
    """What a frame is drawn from. `after` is the hash of what the frame it goes on from was drawn from, and `means` the entering picture averaged down to a few pixels."""

    effect: str
    settings: ContentHash
    after: ContentHash | None
    picture: ContentHash
    means: bytes

    def fits(self, wanted: "_Source", /, *, near: bool) -> bool:
        """Whether a frame drawn from this is the wanted one. `near` accepts a picture no display tells apart, as another GPU renders the same scene."""

        def alike() -> bool:
            held, other = (numpy.frombuffer(source.means, numpy.float32) for source in (self, wanted))
            return numpy.allclose(held, other, rtol=0.0, atol=0.5 / 255.0)

        return (self.settings, self.after) == (wanted.settings, wanted.after) and (self.picture == wanted.picture or (near and alike()))


class _Stored(msgspec.Struct, frozen=True, kw_only=True):
    """A drawn frame in a file that states what it was drawn from."""

    path: Path
    source: _Source

    @classmethod
    def find(cls, path: Path | None, /) -> Outcome[Self | None]:
        """Reads what a frame was drawn from, nothing where there is no file, and a fault for a picture no effect drew."""
        if path is None or not path.is_file():
            return Ok(None)
        decode = catch(msgspec.json.Decoder(_Source).decode, exception=msgspec.DecodeError)
        header = opened(path, lambda image: Ok(image.spec().get_string_attribute(_HEADER)))
        return header.bind(lambda text: decode(text).map_error(lambda _: Fault.of(Reason.OUTSIDE, path.parent, path.name, member="frames of one effect alone"))).map(
            lambda source: cls(path=path, source=source)
        )

    def read(self) -> Outcome[NDArray[numpy.float32]]:
        """Reads the picture."""
        return opened(self.path, lambda image: read_pixels(self.path, image, image.spec()))

    def write(self, picture: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
        """Stores the picture in place of an earlier one, and has Blender read the sequences that show it again."""
        rows, columns, lanes = picture.shape
        attributes = (("compression", OpenImageIO.TypeString, "zip"), (_HEADER, OpenImageIO.TypeString, msgspec.json.encode(self.source).decode()))
        part = Subimage(spec=OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.HALF), attributes=attributes, pixels=lambda: Ok(picture))

        def reloaded(_path: Path) -> NDArray[numpy.float32]:
            folders = ((image, Path(bpy.path.abspath(image.filepath, library=image.library)).parent) for image in bpy.data.images if image.source == "SEQUENCE")
            seq.iter(bpy.types.Image.reload)(image for image, folder in folders if folder == self.path.parent)
            return picture

        return emitted(self.path, (part,)).map(reloaded)


class _Kept(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Last frame of an effect that goes on from picture to picture, without a stream where a stored one was shown."""

    frame: int
    source: _Source
    picture: NDArray[numpy.float32]
    stream: Stream | None


class _Moment(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One frame of an effect in one view: the file it belongs in, and the frame it goes on from.

    `path` is `None` where nothing is stored, `private` marks a render that is a step of another picture, as a preview is,
    and `first` a frame that goes on from none.
    """

    stage: Stage
    path: Path | None
    private: bool
    first: bool
    past: _Kept | None

    @property
    def before(self) -> int:
        """Frame of the scene before this one."""
        return self.stage.scene.frame_current - self.stage.scene.frame_step

    @property
    def reached(self) -> bool:
        """Whether everything the frame goes on from was drawn in this render."""
        return self.first or (self.past is not None and self.past.stream is not None)

    def prior(self) -> Outcome[_Source | None]:
        """Reads what the frame before was drawn from, which carries a change on to every frame after it.

        Returns:
            That of the frame before, nothing for a first frame, or where the stored ones back to the first no longer follow each other.
        """

        def stored(path: Path, /) -> Generator[Outcome[_Source | None]]:
            for number in range(self.before, -1, -self.stage.scene.frame_step):
                found = _Stored.find(path.with_stem(f"{number:04}")).map(lambda held: None if held is None else held.source)
                yield found
                match found:
                    case Ok(_Source() as source) if source.after is not None:
                        pass
                    case _:
                        return

        def unbroken(sources: tuple[_Source | None, ...], /) -> _Source | None:
            whole = bool(sources) and sources[-1] is not None and sources[-1].after is None
            linked = (later is not None and earlier is not None and later.after == content_hash(_Source, earlier) for later, earlier in pairwise(sources))
            return sources[0] if whole and all(linked) else None

        path = self.path
        if self.first or self.past is not None or path is None:
            return Ok(None if self.past is None else self.past.source)
        return completed(stored(path)).map(unbroken)


class DrawnEffect(StagedEffect, frozen=True, kw_only=True):
    """Effect on a finished picture that an operation of the native library draws.

    Each frame is stored in `folder` with what it was drawn from. A Mac draws a frame again once that changes. Any other
    machine shows the stored one while it still fits, and the compositor shows the stored frames as the artist works.
    An effect that `keeps` something goes on from the frame before, so its frames are drawn in order.
    """

    keeps: ClassVar[bool] = False

    folder: Annotated[str, Fixed, msgspec.Meta(description="Folder of the drawn frames, one for each effect. Without one they are drawn at each render and the compositor shows none")] = ""

    @abstractmethod
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """States the operation of a frame.

        Args:
            stage: Frame to draw, with the grids of its picture and camera.
            picture: Entering picture as premultiplied display color, rows top first.
            before: Picture that entered at the frame before, for an effect that goes on from it.
            queue: Uploads the pictures the operation reads.
        """

    @abstractmethod
    def started(self, frame: Input[float], /) -> Input[float]:
        """Lies above 0 at each frame of the scene the effect draws, read in the graph and at the values of a frame."""

    @property
    def files(self) -> tuple[str, ...]:
        """Files the effect reads besides the entering picture."""
        return ()

    @property
    @override
    def has_preparation(self) -> bool:
        return self._runs(inf)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Shows the frame just prepared, else the stored one, and the entering picture where none is stored."""
        if inputs.context.image is not None or not self.folder:
            return Ok(inputs.color)
        render, frame = inputs.context.scene.render, Expr(kind=bpy.types.CompositorNodeSceneTime, socket="Frame")

        def shown(view: str) -> Expr:
            stored = image_texture(FileImage(path=str(PurePosixPath(self.folder, view, f"{1:04}.exr")), settings=_DISPLAY_DATA, frames=_EVERY_FRAME))
            there = math("MULTIPLY", math("GREATER_THAN", dimensions(stored)["X"], 0.0), math("GREATER_THAN", self.started(frame), 0.0))
            return switch(there, inputs.color, uv_mapped(stored, PixelGrid.of(inputs.color).base))

        views = tuple((view.name, shown(view.name)) for view in render.views if view.use) if render.use_multiview else ()
        return Ok(Expr(kind=bpy.types.CompositorNodeSwitchView, inputs=views, socket="Image", socket_type=bpy.types.NodeSocketColor) if views else shown(""))

    # --- [PREPARATION]

    def _runs(self, frame: float, /) -> bool:
        match self.started(frame):
            case int() | float() as amount:
                return amount > 0.0
            case bound:
                raise TypeError(f"started reads {bound.kind.__name__}, not a value")

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Draws and stores the frame on a Mac, and loads the stored one elsewhere.

        Returns:
            The drawn picture, nothing before the effect starts, or a fault for a frame that neither a file holds nor this machine can draw.
        """
        scene, number, before = stage.scene, stage.scene.frame_current, stage.scene.frame_current - stage.scene.frame_step
        view = stage.image.spec().get_string_attribute("view") if scene.render.use_multiview else ""
        if not self._runs(number):
            return Ok(NOTHING)
        private, held = (scene.original or scene).session_uid in private_scenes(), stage.state
        moment = _Moment(
            stage=stage,
            path=None if private or not self.folder else Path(bpy.path.abspath(self.folder), view, f"{number:04}.exr"),
            private=private,
            first=not self.keeps or before < 0 or not self._runs(before),
            past=held if isinstance(held, _Kept) and held.frame == before else None,
        )
        return pixels(stage.image).bind(lambda picture: combined(self._source(moment, picture), _Stored.find(moment.path)).bind(partial(self._chosen, moment, picture)))

    def _source(self, moment: _Moment, picture: NDArray[numpy.float32], /) -> Outcome[_Source]:
        """States what the frame has to be drawn from now."""
        stage, (rows, columns, _) = moment.stage, picture.shape

        def stated(means: NDArray[numpy.float32], files: tuple[ContentHash, ...], prior: _Source | None) -> _Source:
            settings = content_hash(type(self), msgspec.structs.replace(self, folder=""), stage.scene.frame_current, stage.rasters, rate(stage.scene), files)
            after = None if prior is None else content_hash(_Source, prior)
            return _Source(effect=f"{stage.scene.name}/{stage.name}", settings=settings, after=after, picture=content_hash(DrawnEffect, arrays=(picture,)), means=means.tobytes())

        means = reduced(picture, (0.0, 0.0, columns, rows), (min(columns, 32), min(rows, 18)))
        return combined(means, accumulated(map(_file_hash, self.files)), moment.prior()).map(stated)

    def _chosen(self, moment: _Moment, picture: NDArray[numpy.float32], wanted: _Source, stored: _Stored | None, /) -> Outcome[Option[Prepared]]:
        """Decides between the stored frame and a drawing. An effect that goes on draws a frame it has stored too, so that the next one can go on from it."""
        name, frame, library = moment.stage.name, moment.stage.scene.frame_current, _open_library()
        fitting = stored if stored is not None and stored.source.fits(wanted, near=library.is_error()) else None
        match library:
            case Ok(_) if stored is not None and fitting is None and stored.source.effect != wanted.effect:
                return Error(Fault.of(Reason.OUTSIDE, name, stored.path.parent, member=f"a folder of its own, as this one holds the frames of {stored.source.effect}"))
            case Ok(effects) if moment.reached and (self.keeps or fitting is None):
                return self._drawn(moment, picture, wanted, fitting, effects)
            case _ if fitting is not None:
                return fitting.read().bind(partial(self._answered, moment, picture, fitting.source, None))
            case _ if moment.private:
                return Ok(NOTHING)
            case Error(faults):
                return Error(Fault.of(Reason.UNMET, name, faults[0].message, member=f"a Mac to draw frame {frame}, for which no stored frame fits"))
            case _:
                return Error(Fault.of(Reason.UNMET, name, member=f"frame {moment.before} drawn in the same render, from which frame {frame} goes on"))

    def _drawn(self, moment: _Moment, picture: NDArray[numpy.float32], wanted: _Source, fitting: _Stored | None, effects: EffectLibrary, /) -> Outcome[Option[Prepared]]:
        """Draws the frame and stores it, or answers with the stored one where that fits, so effects after this one see the same pixels."""
        past = moment.past
        stream = Ok(None) if not self.keeps else effects.create_stream() if past is None or past.stream is None else Ok(past.stream)

        def ran(stream: Stream | None, drawing: Drawing) -> Outcome[Option[Prepared]]:
            operation = msgspec.structs.replace(drawing.operation, stream=stream)

            def stored(textures: tuple[Mapping[str, Texture], ...]) -> Outcome[NDArray[numpy.float32]]:
                values = drawing.finished(textures[0][operation.outputs[0]].read().astype(numpy.float32)).astype(numpy.float16).astype(numpy.float32)
                if fitting is not None:
                    return fitting.read()
                return Ok(values) if moment.path is None else _Stored(path=moment.path, source=wanted).write(values)

            return effects.draw(operation).bind(stored).bind(partial(self._answered, moment, picture, wanted if fitting is None else fitting.source, stream))

        return combined(stream, self.drawing(moment.stage, picture, None if past is None else past.picture, effects.native.queue)).bind(ran)

    def _answered(self, moment: _Moment, picture: NDArray[numpy.float32], source: _Source, stream: Stream | None, values: NDArray[numpy.float32], /) -> Outcome[Option[Prepared]]:
        """Hands the picture to the compositor, with what the next frame goes on from where the effect keeps something."""
        state = _Kept(frame=moment.stage.scene.frame_current, source=source, picture=picture, stream=stream)
        return located(values, moment.stage.image).map(lambda image: Some(Stateful(image=image, state=state) if self.keeps else image))


# --- [FILM]


class FilmBurnLook(DescribedEnum):
    """How the film gives way."""

    STUCK_FRAME = auto(), "Blisters, browns and chars, then tears open, as a frame stuck in a projector does"
    CLEARED_EMULSION = auto(), "The emulsion melts and runs off clear film before the film opens"


class FilmBurn(DrawnEffect, frozen=True, kw_only=True):
    """Burns the picture as a frame of film stopped before the lamp, its bright parts lasting longest."""

    seconds: Annotated[Input[NonNegative], msgspec.Meta(description="Time the lamp has burned the frame, keyed up from 0, where the film still runs", extra={"usual": (0.0, 10.0)})] = 3.0
    look: Annotated[FilmBurnLook, Fixed, msgspec.Meta(description="How the film gives way")] = FilmBurnLook.STUCK_FRAME
    center: Annotated[tuple[float, float], msgspec.Meta(description="Hottest place in frame fractions")] = (0.65, 0.38)
    radius: Annotated[float, msgspec.Meta(ge=0.02, description="Reach of the lamp's heat from there, over greater frame side", extra={"usual": (0.05, 0.6)})] = 0.17
    absorption: Annotated[Unit, msgspec.Meta(description="Share of the heat that follows the picture. At 1 bright parts stay cool, so a window shows until the film around it gives way")] = 0.7
    unevenness: Annotated[float, msgspec.Meta(ge=0.0, le=4.0, description="Variation of the heat from place to place", extra={"usual": (0.0, 0.25)})] = 0.06
    film_width: Annotated[
        float, msgspec.Meta(ge=1.0, le=70.0, description="Width of the frame on the film in millimeters, which sizes blisters and grain: 5.8 in Super 8, 10.3 in 16 mm, 22 in 35 mm")
    ] = 5.79
    reveal: Annotated[bool, msgspec.Meta(description="Let what lies beneath show through the hole in place of the lamp")] = False
    seed: Seed = 0

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return self.seconds

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """Lays the frame on film of its width and burns it from the start, so any frame is drawn alone."""
        data, camera = stage.rasters
        rows, columns = data.shape
        wide, high = _extent(camera)
        across, up = map(float, data.step)
        pixel = 1000.0 * self.film_width * across / wide
        right = camera.bounds.left + self.center[0] * wide - (data.bounds.left + data.bounds.right) / 2.0
        down = (data.bounds.bottom + data.bounds.top) / 2.0 - camera.bounds.bottom - self.center[1] * high
        lamp = {"center": (pixel * right / across, pixel * down / up), "beam": pixel * self.radius * max(wide, high) / across, "absorption": self.absorption, "unevenness": self.unevenness}
        gauge = {"base": None, "picture": (pixel * columns, pixel * rows), "pitch": pixel * rows, "rate": rate(stage.scene)}
        record = {
            "seconds": self.seconds,
            "burn": {"base": self.look.name.lower(), "lamp": lamp},
            "stop": {"base": None},
            "frame": {"gauge": gauge, "stage": "print", "reel": self.seed, "pixel": pixel},
        }

        def shown(light: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            """Takes the lamp out of the hole where what lies beneath shows, as the library gives white light there and the share of film as alpha."""
            film = light[..., 3:]
            color, alpha = (light[..., :3] - (1.0 - film), film) if self.reveal else (light[..., :3], numpy.ones_like(film))
            return _display(numpy.concatenate((numpy.maximum(color, 0.0), alpha), axis=-1))

        def stated(entering: Texture) -> Drawing:
            return Drawing(operation=Operation(name="imaging_film_burn", record=record, size=(columns, rows), inputs={"picture": entering}, outputs=("transmitted",)), finished=shown)

        return queue.upload(_light(picture)).map(stated)


# --- [VIDEO]


class _Motion(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Way each point of a picture came from the one before it, `seconds` earlier in its clip, and the pace the clip runs at."""

    vectors: Result
    seconds: float
    pace: float = 1.0
    fit: str = "stretched"

    @classmethod
    def between(cls, size: tuple[int, int], seconds: float, first: Texture, second: Texture, /) -> Self:
        """Follows every point of the later picture back into the earlier one."""
        return cls(vectors=Operation(name="imaging_flow", record=_FOOTAGE, size=size, inputs={"first": first, "second": second}, outputs=("backward",)).result("backward"), seconds=seconds)

    @property
    def record(self) -> dict[str, object]:
        """What the vectors mean, as a codec reads them."""
        return {"field": {"across": (1.0, 0.0), "down": (0.0, 1.0), "span": -self.seconds, "confident": 1, "fit": self.fit}, "pace": self.pace}


class Datamosh(DrawnEffect, frozen=True, kw_only=True):
    """Drags the picture along the motion of another clip, as video does whose whole pictures were lost."""

    keeps = True

    clip: Annotated[FilePath | None, Fixed, msgspec.Meta(description="Clip whose motion drags the picture, starting over at its end. The picture's own motion without one")] = None
    start: Annotated[int, Fixed, msgspec.Meta(ge=0, description="Frame that shows whole. The picture comes apart after it")] = 1
    speed: Annotated[float, msgspec.Meta(description="Speed of the clip against the scene, backward below 0", extra={"usual": (-2.0, 2.0)})] = 1.0
    force: Annotated[float, msgspec.Meta(description="Distance the picture moves for each step of the motion", extra={"usual": (0.0, 3.0)})] = 1.0
    light_loss: Annotated[Unit, msgspec.Meta(description="Share of new light that is lost. The picture heals at 0")] = 1.0
    color_loss: Annotated[Unit, msgspec.Meta(description="Share of new color that is lost. Alone it leaves old color under new light")] = 1.0
    breakthrough: Annotated[Unit, msgspec.Meta(description="Share of the new picture that comes through where it changes most")] = 1.0
    recovery: Annotated[NonNegative, msgspec.Meta(description="Rate per second at which the new picture fades back in", extra={"usual": (0.0, 10.0)})] = 0.0
    block: Annotated[NonNegative, msgspec.Meta(description="Side of a block over greater frame side, taken to 8, 16, 32 or 64 pixels", extra={"usual": (0.004, 0.03)})] = 0.0125

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return frame - (self.start - 1)

    @property
    @override
    def files(self) -> tuple[str, ...]:
        return () if self.clip is None else (self.clip,)

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """Codes the frame by its own motion, and shows what a decoder makes of it that moves its last picture by the clip's."""
        rows, columns, _ = picture.shape
        since, step, fps = stage.scene.frame_current - self.start, stage.scene.frame_step, rate(stage.scene)
        side = 2 ** min(max(round(log2(max(self.block * max(rows, columns), 1.0))), 3), 6)

        def followed(clip: Clip) -> Outcome[_Motion]:
            """Reads the motion of the clip at this time from the picture it shows and the one before."""
            if len(clip.times) < 2:
                return Error(Fault.of(Reason.OUTSIDE, stage.name, clip.path, member="a clip of two pictures or more"))
            number = max(bisect_right(clip.times, since / fps * self.speed % (clip.times[-1] + clip.durations[-1])) - 1, 1)
            pictures = clip.frames((number - 1, number), lambda _, codes: queue.upload(_light(numpy.divide(codes, 255.0, dtype=numpy.float32))))
            passed = clip.times[number] - clip.times[number - 1]
            return pictures.map(lambda pair: msgspec.structs.replace(_Motion.between(clip.size, passed, pair[0], pair[1]), pace=self.speed, fit="covering"))

        def stated(entering: Texture, own: _Motion | None, dragged: _Motion | None) -> Drawing:
            motions = {role: motion for role, motion in (("motion", own), ("drag", dragged)) if motion is not None}
            stream = {
                "base": "datamosh",
                **{role: motion.record for role, motion in motions.items()},
                "partition": {"largest": side, "smallest": side},
                "damage": {"corrections": (self.light_loss, self.color_loss), "blocks": (1.0 - self.breakthrough,) * 2, "overshoot": self.force - 1.0, "recovery": self.recovery},
                "interval": step / fps,
                "time": since / fps,
                "frame": since // step,
            }
            inputs = {"picture": entering, **{role: motion.vectors for role, motion in motions.items()}}
            return Drawing(operation=Operation(name="imaging_codec", record={"stream": stream}, size=(columns, rows), inputs=inputs, outputs=("shown",)))

        own = Ok(None) if before is None else combined(queue.upload(_light(before)), queue.upload(_light(picture))).map(partial(_Motion.between, (columns, rows), step / fps))
        dragged = Ok(None) if self.clip is None else _clip(self.clip).bind(followed)
        return combined(queue.upload(picture), own, dragged).map(stated)


# --- [PRINT]


class HalftonePress(DescribedEnum):
    """Press and paper of a print."""

    NEWSPRINT = auto(), "Newspaper ink spreading into gray, absorbent paper"
    OFFSET = auto(), "Offset ink held sharp on coated paper"


class FormScreen(DescribedEnum):
    """Marks of a screen whose rows bend along what the picture shows."""

    DOTS_ALONG_FORM = auto(), "Dots that grow with the tone"
    LINES_ALONG_FORM = auto(), "Lines that swell with the tone"
    ENGRAVED_ALONG_FORM = auto(), "Engraved lines, crossed by a second set in the shadows"
    DOTS_SLIDING_ALONG_FORM = auto(), "Dots of one size that crowd together in the shadows"


class ContourHalftone(DrawnEffect, frozen=True, kw_only=True):
    """Prints the picture in dots or lines whose rows bend along its forms, as over the folds of a sleeve."""

    screen: Annotated[FormScreen, Fixed, msgspec.Meta(description="Marks the rows are made of")] = FormScreen.DOTS_ALONG_FORM
    press: Annotated[HalftonePress, Fixed, msgspec.Meta(description="Press and paper of the print")] = HalftonePress.NEWSPRINT
    inks: Annotated[HalftoneInks, Fixed, msgspec.Meta(description="How many inks print")] = HalftoneInks.MONO
    ruling: Annotated[float, msgspec.Meta(ge=1.0, description="Rows per inch of print: 45 to 65 in comics, 85 in newspapers, 133 and more in magazines", extra={"usual": (30.0, 175.0)})] = 45.0
    print_width: Annotated[float, msgspec.Meta(ge=1.0, description="Greater side of the print in millimeters", extra={"usual": (50.0, 1000.0)})] = 100.0
    angle: Annotated[float, msgspec.Meta(description="Turn of the rows from the form they follow", extra={"unit": "rad"})] = 0.0

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return 1.0

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """Lays the rows anew along the folds of this picture and prints each ink on them, so any frame is drawn alone."""
        data, camera = stage.rasters
        rows, columns = data.shape
        press, meters = self.press.name.lower(), self.print_width / 1000.0 / max(_extent(camera))
        sheet, turns = tuple(side * meters for side in _extent(data)), {"black": 0.0} if self.inks is HalftoneInks.MONO else _TURNS
        plates = tuple(
            {
                "base": press,
                "ink": f"{press}_{ink}",
                "screen": {"base": self.screen.name.lower(), "ruling": self.ruling, "angle": self.angle + turn, "field": field},
                "neutral": 0.0 if ink != "black" else 0.6 if len(turns) > 1 else 1.0,
            }
            for field, (ink, turn) in enumerate(turns.items())
        )
        record = {"process": {"base": press, "size": sheet}, "sheet": {"base": "flat", "paper": {"size": sheet}}, "plates": plates, "columns": columns, "rows": rows}

        def stated(entering: Texture) -> Drawing:
            operation = Operation(name="imaging_print", record=record, size=(columns, rows), inputs={"picture": entering}, outputs=("reflectance",))
            return Drawing(operation=operation, finished=lambda reflected: _display(reflected * picture[..., 3:]))

        return queue.upload(_light(picture)).map(stated)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _open_library() -> Outcome[EffectLibrary]:
    """Opens the native library once for the session, as it compiles its pipelines on first use."""
    return Queue.open().bind(EffectLibrary.open)


def _light(display: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    return applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), display)


def _display(light: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    return applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), light)


def _extent(raster: Raster, /) -> tuple[float, float]:
    return raster.bounds.right - raster.bounds.left, raster.bounds.top - raster.bounds.bottom


def _read_once[T](read: Callable[[Path], Outcome[T]], /) -> Callable[[str], Outcome[T]]:
    """Reads a file again only once it was written again."""

    @cache
    def held(path: Path, _modified: int) -> Outcome[T]:
        return read(path)

    def current(path: str) -> Outcome[T]:
        file = Path(bpy.path.abspath(path))
        return catch(Path.stat, exception=OSError)(file).map_error(partial(Fault.of, Reason.UNREADABLE, file)).bind(lambda found: held(file, found.st_mtime_ns))

    return current


_file_hash: Final = _read_once(file_hash)
_clip: Final = _read_once(Clip.read)

# --- [COMPOSITION] ----------------------------------------------------------------------


def _beside[E: DrawnEffect](kind: type[E], /) -> Callable[[bpy.types.Scene], E]:
    """Starts a new effect with a folder beside the saved file."""
    return lambda _scene: kind(folder=f"//{item_key(kind)}" if bpy.data.filepath else "")


film_burn: Final = CompositorEffect(
    FilmBurn, category="Creative", mix=Mix.RESULT, source=_beside(FilmBurn), synonyms=("fire", "melt", "projector", "celluloid", "stuck frame", "burn through", "emulsion", "hole")
)
datamosh: Final = CompositorEffect(
    Datamosh,
    category="Creative",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    source=lambda scene: msgspec.structs.replace(_beside(Datamosh)(scene), start=scene.frame_start),
    synonyms=("tear", "glitch", "pixel bleeding", "codec", "compression", "smear", "drag", "motion transfer", "p-frames"),
)
contour_halftone: Final = CompositorEffect(
    ContourHalftone,
    category="Creative",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    source=_beside(ContourHalftone),
    synonyms=("engraving", "folds", "form", "dots", "lines", "hatching", "banknote", "screen", "comic", "flow"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ContourHalftone", "Datamosh", "Drawing", "DrawnEffect", "FilmBurn", "FilmBurnLook", "FormScreen", "HalftonePress", "contour_halftone", "datamosh", "film_burn"]
