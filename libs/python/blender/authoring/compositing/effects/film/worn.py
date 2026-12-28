"""A finished picture as worn film shows it: the grain of its stock, the marks and age of its strip, the gate it runs through and the light that leaked in."""

from collections.abc import Mapping
from enum import auto
from functools import partial
from typing import Annotated, Final, override

import bpy
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.metal import Queue, Texture
from rasm.compositing.effects.declaration import CompositorEffect, EffectScale, Mix, Stage, Start
from rasm.compositing.effects.drawn import Drawing, DrawnEffect, from_display, open_library, own_folder, to_display
from rasm.compositing.operations.motion import rate
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.values import Input
from rasm.nodes.interfaces.sockets import Fixed, PanelToggle
from rasm.rasters.frames import Raster
from rasm.rasters.sampling.noise import Seed
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Unit
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.operations import Operation

# --- [TYPES] ----------------------------------------------------------------------------

# --- [LOOKS]


class FilmGauge(DescribedEnum):
    """Film the picture lies on."""

    SUPER_35 = auto(), "Cinema film with the whole width for the picture, 24.9 mm"
    ACADEMY_35 = auto(), "Cinema film beside a sound track, 22 mm"
    VISTAVISION = auto(), "35 mm film run sideways, 37.7 mm, so scratches lie along the picture"
    LARGE_65 = auto(), "65 mm film, 52.5 mm"
    IMAX = auto(), "65 mm film run sideways, 70.4 mm"
    SUPER_16 = auto(), "Film of documentaries and television, 12.5 mm"
    STANDARD_16 = auto(), "16 mm film with room for sound, 10.3 mm"
    SUPER_8 = auto(), "Home movies from 1965 on, 5.8 mm at 18 frames a second"
    STANDARD_8 = auto(), "Home movies before that, 4.8 mm at 16 frames a second"
    STILL_35 = auto(), "A photograph on 35 mm film, 36 mm"
    MEDIUM_645 = auto(), "A photograph on roll film, 56 mm"

    @property
    def native(self) -> str:
        """Name of the look in the native library."""
        return self.name.replace("_", "").lower()


class FilmProcess(DescribedEnum):
    """Film in the camera, and what it was printed on."""

    DAYLIGHT = auto(), "Daylight negative on print film"
    TUNGSTEN = auto(), "Tungsten negative on print film"
    NOSTALGIA = auto(), "Portrait negative with light to spare, on print film"
    SILVER = auto(), "Black and white negative on print film"
    REMOVED_BACKING = auto(), "Tungsten negative without its backing, so lamps glow red"
    BLEACH_BYPASS = auto(), "Print that kept its silver, dark and pale"
    CROSS_PROCESS = auto(), "Slide film in the chemistry of a negative"
    THREE_STRIP = auto(), "Three black and white strips printed as dyes"
    PAPER_PRINT = auto(), "Portrait negative enlarged on color paper"
    SILVER_PRINT = auto(), "Black and white negative enlarged on paper"
    SCAN = auto(), "Portrait negative seen by a scanner"
    SLIDE = auto(), "Slide film seen by its own light"
    KODACHROME = auto(), "Kodachrome seen by its own light"
    INSTANT = auto(), "Instant film"
    KODACHROME_COPY = auto(), "Kodachrome copied on Kodachrome"
    SILVER_COPY = auto(), "Kodachrome copied in black and white"
    TELEVISION_COPY = auto(), "Black and white copy for television"

    @property
    def is_seen_itself(self) -> bool:
        """Whether the film of the camera is looked at in the end, as nothing was printed."""
        return self in {FilmProcess.SCAN, FilmProcess.SLIDE, FilmProcess.KODACHROME, FilmProcess.INSTANT}


class FilmAge(DescribedEnum):
    """What the years did to the strip."""

    PRINT = auto(), "Nothing, seen by the lamp of a projector"
    SCANNED = auto(), "Nothing, seen by a scanner, which shows both edges of a scratch alike"
    AGED = auto(), "A part of the cyan is gone and the film yellowed"
    FADED = auto(), "Most of the cyan is gone, as in prints of the 1970s"
    VINEGAR = auto(), "Decayed in its roll, pale but for spots around dust and hair"


class FilmGate(DescribedEnum):
    """Machine the film runs through."""

    PROJECTOR = auto(), "Rounded opening with a soft edge, and film that weaves and breathes"
    CAMERA = auto(), "Whole picture, held by pins"
    SUPER8_CAMERA = auto(), "Whole picture, stepped by a cartridge without pins"
    SCANNER = auto(), "Whole picture that hardly moves"
    FILED = auto(), "Filed opening with a bevel that catches the lamp"
    SIXTEEN_MILLIMETER_PRINT = auto(), "Whole picture, new in place at each frame, as measured on a print of 1928"
    HAND_CRANKED = auto(), "Whole picture that jumps along the film, as measured on a strip of 1906"


class FilmLeak(DescribedEnum):
    """Light that reached the film past the lens."""

    NONE = auto(), "No light leaked in"
    CAMERA_BACK = auto(), "Through gaps in the back of the camera, for the whole shot"
    SLIT = auto(), "A narrow bar of light behind the gate"
    EDGE_FOG = auto(), "Along the edge of the roll before it ran, back at each turn"
    ROLL_END = auto(), "Over the end of a roll that lay open"


class FilmJoint(DescribedEnum):
    """What lies on the line before a frame."""

    NONE = auto(), "Film in one piece"
    SPLICE = auto(), "Two pieces laid over one another"
    CEMENTED_SPLICE = auto(), "The same with cement that ran into the emulsion"
    TAPE = auto(), "A strip of tape"
    TEAR = auto(), "A tear from the edge of the film"


# --- [CONTROLS]

type Share = Annotated[float, msgspec.Meta(ge=0.0, le=100.0)]


class StripMarks(msgspec.Struct, frozen=True, kw_only=True):
    """Marks that travel with the strip. At 1 each comes as often as on a strip in fair use, at 0 not at all."""

    dust: Annotated[Share, msgspec.Meta(description="Specks on the strip that is seen, dark but for a negative under a scanner", extra={"usual": (0.0, 5.0)})] = 1.0
    negative_dirt: Annotated[Share, msgspec.Meta(description="Specks on the negative, which print white", extra={"usual": (0.0, 5.0)})] = 0.0
    short_fibers: Annotated[Share, msgspec.Meta(description="Short pale fibers", extra={"usual": (0.0, 5.0)})] = 0.0
    lint: Annotated[Share, msgspec.Meta(description="Long curled fibers", extra={"usual": (0.0, 10.0)})] = 1.0
    scratches: Annotated[Share, msgspec.Meta(description="Scratches along the film", extra={"usual": (0.0, 10.0)})] = 1.0
    abrasion: Annotated[Share, msgspec.Meta(description="Bursts of fine short scratches", extra={"usual": (0.0, 5.0)})] = 1.0
    cinch: Annotated[Share, msgspec.Meta(description="Close scratches of a roll pulled tight", extra={"usual": (0.0, 5.0)})] = 0.0
    chips: Annotated[Share, msgspec.Meta(description="Places where the emulsion broke off", extra={"usual": (0.0, 5.0)})] = 0.0
    mold: Annotated[Share, msgspec.Meta(description="Forked colonies", extra={"usual": (0.0, 5.0)})] = 0.0
    water: Annotated[Share, msgspec.Meta(description="Rings of dried drops", extra={"usual": (0.0, 5.0)})] = 0.0
    runs: Annotated[int, msgspec.Meta(ge=0, le=1000000, description="Times the film went through a projector, a hundred doubling its scratches and chips")] = 0
    base_line: Annotated[bool, msgspec.Meta(description="Draw a pale line through the whole reel")] = False
    tide_lines: Annotated[bool, msgspec.Meta(description="Stain the lines between frames, as water does that crept in there")] = False


class StripEvents(msgspec.Struct, frozen=True, kw_only=True):
    """What happens to the strip at one frame of the scene."""

    joint: Annotated[FilmJoint, Fixed, msgspec.Meta(description="What lies on the line before the frame")] = FilmJoint.NONE
    joint_frame: Annotated[int, msgspec.Meta(ge=0, description="First frame after the joint")] = 1
    scratch_frame: Annotated[int, msgspec.Meta(ge=0, description="Frame at which a burr begins to cut a line, for forty frames of film. 0 for none")] = 0
    reel_end: Annotated[int, msgspec.Meta(ge=0, description="Last frame of the reel, toward which marks gather. 0 for none")] = 0


class GatePassage(msgspec.Struct, frozen=True, kw_only=True):
    """Gate the film runs through, whose own marks stay in place."""

    use: PanelToggle = True
    look: Annotated[FilmGate, Fixed, msgspec.Meta(description="Machine the film runs through")] = FilmGate.PROJECTOR
    movement: Annotated[float, msgspec.Meta(ge=0.0, le=10.0, description="Weave, jump and breathing of the film against those of the machine", extra={"usual": (0.0, 4.0)})] = 1.0
    opening: Annotated[tuple[float, float], msgspec.Meta(description="Width and height against those of the machine. A larger opening shows the line between frames")] = (1.0, 1.0)
    center: Annotated[tuple[float, float], msgspec.Meta(description="Place of the cut in micrometers right and down from the center of the frame")] = (0.0, 0.0)
    clearance: Annotated[Share, msgspec.Meta(description="Gap between mask and film against that of the machine. Zero casts a sharp shadow")] = 1.0
    filing: Annotated[Share, msgspec.Meta(description="Burrs and bevel against the cut of the machine. Zero leaves an even edge")] = 1.0
    flicker: Annotated[float, msgspec.Meta(ge=0.0, le=8.0, description="Deviation of the lamp in stops", extra={"usual": (0.0, 0.3)})] = 0.0
    hair: Annotated[bool, msgspec.Meta(description="Hang a hair in a corner of the gate, where it trembles")] = False
    dust: Annotated[Share, msgspec.Meta(description="Specks caught in the gate. 1 for a gate in fair use", extra={"usual": (0.0, 5.0)})] = 0.0


class WornFilm(DrawnEffect, frozen=True, kw_only=True):
    """Shows the picture as film that ran through many machines, its colors its own or those of the stock."""

    gauge: Annotated[FilmGauge, Fixed, msgspec.Meta(description="Film the picture lies on. A narrow one shows grain, marks and movement larger")] = FilmGauge.SUPER_35
    process: Annotated[FilmProcess, Fixed, msgspec.Meta(description="Film in the camera, and what it was printed on")] = FilmProcess.DAYLIGHT
    color: Annotated[Unit, msgspec.Meta(description="Share of the film's own color and tone. At 0 the picture keeps its colors and takes grain, halo and wear alone")] = 0.0
    grain: Annotated[float, msgspec.Meta(ge=0.0, le=10.0, description="Grain against that of the stock", extra={"usual": (0.0, 2.0)})] = 1.0
    age: Annotated[FilmAge, Fixed, msgspec.Meta(description="What the years did to the strip")] = FilmAge.PRINT
    marks: StripMarks = StripMarks()
    events: StripEvents = StripEvents()
    gate: GatePassage = GatePassage()
    leak: Annotated[FilmLeak, Fixed, msgspec.Meta(description="Light that reached the film past the lens")] = FilmLeak.NONE
    leak_light: Annotated[Share, msgspec.Meta(description="That light against the one of the leak chosen", extra={"usual": (0.0, 4.0)})] = 1.0
    leak_frame: Annotated[int, msgspec.Meta(ge=0, description="Frame of the scene at which it begins")] = 1
    seed: Seed = 0

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return 1.0

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """Photographs the picture, wears the strip and runs it through the gate, each by the time of the frame, so any frame is drawn alone."""
        rows, columns, _ = picture.shape
        origin, whole = _window(*stage.rasters)

        def worn(library: EffectLibrary, entering: Texture) -> Drawing:
            record = {**self._photograph(stage.scene, library), "origin": origin, "whole": whole}
            return Drawing(operation=Operation(name="imaging_film", record=record, size=(columns, rows), inputs={"scene": entering}), finished=to_display)

        return combined(open_library(), queue.upload(from_display(picture))).map(worn)

    def _photograph(self, scene: bpy.types.Scene, library: EffectLibrary, /) -> Mapping[str, object]:
        """States the film of a scene at its frame, all but where the picture lies on it. The film that ran through the gate, with its joints and lines, is the negative where the print is on paper."""
        looks = partial(_look, library)
        gauge, marks, events = looks("imaging_film_gauge", self.gauge.native), self.marks, self.events
        (enlarged,), (pace,) = looks("imaging_film_process", self.process.name.lower())["printing.enlargement"], gauge["rate"]
        on_paper = enlarged > 1.0
        across = gauge["picture"][1 if "travel" in gauge else 0] / looks("imaging_film_gauge", FilmGauge.SUPER_35.native)["picture"][0]

        def begun(frame: int) -> int:
            """Number of the film's frame that shows at a frame of the scene."""
            return int(max(frame, 0) / rate(scene) * pace + 1.0 / 256.0)

        def scattered(look: str, share: float) -> tuple[Mapping[str, object], ...]:
            return ({"base": look, **_scaled(looks("imaging_film_marks", look), share, "density", "gained")},) if share > 0.0 else ()

        def placed(look: str, frame: int | None = None) -> tuple[Mapping[str, object], ...]:
            """Mark set by hand, as far across a narrower film as across that of the look, on the reel or from a frame on."""
            spanned = {} if frame is None else {"span": {"first": begun(frame)}}
            return ({"base": look, **_scaled(looks("imaging_film_marks", look), across, "across"), **spanned},)

        def worn(marks: tuple[Mapping[str, object], ...]) -> Mapping[str, object]:
            """Marks of a strip or gate, most of them where the reel ends, as the event rises to the middle of its frames."""
            lifted = (
                {"events": ({"base": "reel_end", "span": {"first": begun(events.reel_end) + 1 - int(looks("imaging_film_event", "reel_end")["span.count"][0]) // 2}},)} if events.reel_end > 0 else {}
            )
            return {"wear": {"marks": marks, **lifted}} if marks else {}

        kinds = ("dust", "short_fibers", "lint", "scratches", "abrasion", "cinch", "chips", "mold", "water")
        strewn = tuple(mark for kind in kinds for mark in scattered(kind, getattr(marks, kind)))
        run = (
            *(placed("base_line") if marks.base_line else ()),
            *(placed("tide_lines") if marks.tide_lines else ()),
            *(() if events.joint is FilmJoint.NONE else placed(events.joint.name.lower(), events.joint_frame)),
            *(placed("running_scratch", events.scratch_frame) if events.scratch_frame > 0 else ()),
        )
        dirt = scattered("negative_dirt", marks.negative_dirt) if self.process is FilmProcess.SCAN or not self.process.is_seen_itself else ()
        strip = {"grain": (self.grain,) * 3, "reel": self.seed}
        aged = {"damage": {"base": self.age.name.lower(), "marking": {"runs": marks.runs}}}
        negative, shown = ((*run, *dirt), strewn) if on_paper else (dirt, (*strewn, *run))
        strips = (
            {"camera": {**strip, **aged, **worn((*strewn, *run, *dirt))}}
            if self.process.is_seen_itself
            else {"camera": {**strip, **({"damage": {"base": "print"}, **worn(negative)} if negative else {})}, "print": {**strip, **aged, **worn(shown)}}
        )

        gate, held = self.gate, looks("imaging_film_gate", self.gate.look.name.lower())
        lamp = {"flicker": gate.flicker, "flutter": 12.0} if gate.flicker > 0.0 else {}
        passing = {
            "base": gate.look.name.lower(),
            "center": gate.center,
            "opening": tuple(length * factor for length, factor in zip(held["opening"], gate.opening, strict=True)),
            **_scaled(held, gate.movement, "weave", "jump", "breathing"),
            **_scaled(held, gate.clearance, "clearance"),
            **_scaled(held, gate.filing, "burrs", "bevel"),
            **lamp,
        }
        caught = (*scattered("gate_dust", gate.dust), *(placed("gate_hair") if gate.hair else ()))
        leak = self.leak.name.lower()
        leaks = () if self.leak is FilmLeak.NONE else ({"base": leak, "span": {"first": begun(self.leak_frame)}, **_scaled(looks("imaging_light_leak", leak), self.leak_light, "exposure")},)
        return {
            "process": {"base": self.process.name.lower()},
            "gauge": {"base": self.gauge.native},
            "seconds": max(scene.frame_current, 0) / rate(scene),
            "finish": {"color": self.color},
            **strips,
            **({"taking" if on_paper else "showing": {"gate": passing, **worn(caught)}} if gate.use else {}),
            **({"leaks": leaks} if leaks else {}),
        }


# --- [OPERATIONS] -----------------------------------------------------------------------


def _look(library: EffectLibrary, record: str, name: str, /) -> Mapping[str, tuple[float, ...]]:
    """Reads the numbers of a native look by member, those at 0 left out."""
    values = library.records.listing.descriptions[record].presets[name].values
    return {path: tuple(lane for lane in lanes if lane is not None) for path, lanes in values.items()}


def _scaled(look: Mapping[str, tuple[float, ...]], share: float, /, *members: str) -> dict[str, tuple[float, ...]]:
    """Returns members of a look at a share of what it states."""
    return {name: tuple(share * lane for lane in look[name]) for name in members if name in look}


def _window(data: Raster, camera: Raster, /) -> tuple[tuple[int, int], tuple[int, int]]:
    """Returns the first pixel of a picture on the frame of film, and the pixels of that frame, which holds the camera frame and all the picture."""
    (across, up), (rows, columns) = map(float, data.step), data.shape
    left, top = min(data.bounds.left, camera.bounds.left), max(data.bounds.top, camera.bounds.top)
    right, bottom = max(data.bounds.right, camera.bounds.right), min(data.bounds.bottom, camera.bounds.bottom)
    column, row = round((data.bounds.left - left) / across), round((top - data.bounds.top) / up)
    return (column, row), (max(round((right - left) / across), column + columns), max(round((top - bottom) / up), row + rows))


# --- [COMPOSITION] ----------------------------------------------------------------------

worn_film: Final = CompositorEffect(
    WornFilm,
    category="Creative",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    main=(WornFilm.marks, StripMarks.dust),
    source=lambda scene: msgspec.structs.replace(own_folder(WornFilm)(scene), leak_frame=scene.frame_start),
    starts=(
        Start(name="Vintage Print", record=WornFilm(age=FilmAge.AGED), synonyms=("faded film", "old film", "yellowed", "aged")),
        Start(
            name="Damaged Print",
            record=WornFilm(age=FilmAge.AGED, marks=StripMarks(dust=2.0, lint=4.0, scratches=6.0, cinch=1.0, chips=1.0, mold=1.0, water=1.0), events=StripEvents(scratch_frame=1)),
            synonyms=("grindhouse", "scratched film", "mold", "archive"),
        ),
        Start(
            name="Home Movie",
            record=WornFilm(gauge=FilmGauge.SUPER_8, process=FilmProcess.KODACHROME, color=1.0, gate=GatePassage(look=FilmGate.SUPER8_CAMERA), leak=FilmLeak.CAMERA_BACK),
            synonyms=("super 8", "8 mm", "kodachrome", "family film"),
        ),
        Start(
            name="Silent Film",
            record=WornFilm(gauge=FilmGauge.ACADEMY_35, process=FilmProcess.SILVER, color=1.0, marks=StripMarks(dust=2.0, scratches=6.0), gate=GatePassage(look=FilmGate.HAND_CRANKED, flicker=0.15)),
            synonyms=("black and white", "hand cranked", "nitrate", "1920s"),
        ),
    ),
    synonyms=("scratches", "dust", "gate weave", "projector", "grain", "film damage", "light leak", "splice", "hair in the gate", "super 8", "16 mm"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FilmAge", "FilmGate", "FilmGauge", "FilmJoint", "FilmLeak", "FilmProcess", "GatePassage", "StripEvents", "StripMarks", "WornFilm", "worn_film"]
