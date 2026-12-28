"""Comparison kits, shared views and privately attributed source evidence."""

from collections.abc import Iterator, Mapping
from enum import auto, StrEnum
from functools import cached_property
from itertools import combinations, islice, pairwise, product
import math
from pathlib import Path
from typing import Final

from expression import Error, Ok, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import platformdirs
from rasm.mahak.grading import Channel, CROP, Kind, Light, STILL, View
from rasm.mahak.patches import Frame, Side

from rasm.mahak.evidence import Anchor, Capture, digest, Provenance, Route
from rasm.rasters.color.colorimetry import srgb_eotf, srgb_oetf
from rasm.rasters.files import images
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write

# --- [VALUES] ---------------------------------------------------------------------------

CACHE: Final = platformdirs.user_cache_path("mahak", ensure_exists=True)
BLIND: Final = 8

# --- [TYPES] ----------------------------------------------------------------------------

type Codes = NDArray[numpy.uint8]


class Half(StrEnum):
    """An anonymous side of a comparison."""

    LEFT = auto()
    RIGHT = auto()


class Role(StrEnum):
    """The purpose for which a pair is shown."""

    BLIND = auto()
    EXCHANGED = auto()
    REAL = auto()
    BAD = auto()


class Pair(msgspec.Struct, frozen=True, kw_only=True):
    """The private attribution of an anonymous comparison."""

    file: str
    role: Role
    left: str
    right: str
    made: Half | None
    twin: str = ""


class Kit(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Every frame and setting that can support a grade, with their source attribution."""

    subject: str
    kind: Kind
    commit: str
    study: str
    seed: int
    frames: tuple[Frame, ...]
    origins: Mapping[Side, Provenance] = {}
    sources: Mapping[Side, str] = {}
    captures: Mapping[Side, tuple[Capture, ...]] = {}
    anchor: Anchor | None = None
    pairs: tuple[Pair, ...] = ()
    faults: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    missing: str = ""
    omitted: tuple[str, ...] = ()

    @property
    def route(self) -> str:
        """Production route of each source recorded in the comparison."""
        return " / ".join(f"{side} {origin.route}" for side, origin in self.origins.items())

    @cached_property
    def digest(self) -> str:
        """Content identity of the comparison shared by its studies."""
        evidence = msgspec.structs.replace(self, study="", pairs=())
        return digest(msgspec.json.encode(evidence, order="deterministic"), Path(__file__), Path(__file__).with_name("judges.py"), Path(__file__).with_name("grading.py"))

    @property
    def folder(self) -> Path:
        """Private evidence of one study."""
        return CACHE / "kits" / self.digest / digest(self.study)

    @cached_property
    def pictures(self) -> Mapping[str, Frame]:
        """The acquired frame behind each picture name."""
        return {frame.file: frame for frame in self.frames}

    def path(self, file: str, /) -> Path:
        """File of a shared view or of this study's assembled evidence."""
        return CACHE / "views" / self.pictures[file].folder / file if file in self.pictures else self.folder / file

    @property
    def real_reference(self) -> bool:
        """Whether the opposite side is identified as a real specimen."""
        reference = self.origins.get(Side.REFERENCE)
        return Side.REFERENCE in self.captures and reference is not None and reference.identified and reference.route is Route.PHOTOGRAPH

    @cached_property
    def matched(self) -> tuple[tuple[Frame, Frame], ...]:
        """Candidate and reference frames sharing an evidence role and compatible presentation."""
        sources = tuple(self.origins.values())
        compatible = len({source.output_transform for source in sources if source.output_transform}) <= 1 and all(
            len({source.settings[key] for source in sources if key in source.settings}) <= 1 for key in ("exposure", "gamma", "look", "view_transform")
        )
        references = {frame.match: frame for frame in self.frames if frame.side is Side.REFERENCE}
        return tuple(
            (frame, other)
            for frame in self.frames
            if compatible and frame.side is Side.OURS and (other := references.get(frame.match)) is not None and frame.source != other.source and comparable(frame, other)
        )

    @cached_property
    def views(self) -> tuple[tuple[Frame, ...], ...]:
        """The matched sides of each view, or a single side for an unopposed subject."""
        return self.matched if Side.REFERENCE in self.origins else tuple((frame,) for frame in self.frames)

    @cached_property
    def stills(self) -> Mapping[str, Frame]:
        """The neutral recognition view first, then all remaining native stills in anonymous order."""
        stills = tuple(pair for pair in self.views if self.kind is Kind.MATERIAL and not pair[0].crop and not pair[0].moving and pair[0].channel is None)
        first = next((pair for pair in stills if pair[0].view in {None, View.ARM} and pair[0].light in {None, Light.OVERCAST}), next(iter(stills), ()))
        others = tuple(frame for pair in stills if pair is not first for frame in pair if min(frame.columns, frame.rows) > CROP)
        draw = numpy.random.default_rng(int(digest(self.digest, self.study, "recognition"), 16))
        held = (group[at] for group in (first, others) for at in draw.permutation(len(group)))
        return {f"still-{index:03}.png": frame for index, frame in enumerate(held, 1)}

    @property
    def coverage(self) -> tuple[str, ...]:
        """Missing evidence on either side of the actual comparisons."""
        matched = tuple(frame for pair in self.matched for frame in pair)
        missing = len(self.frames) - len(matched)
        sides = tuple(tuple(frame for frame in matched if frame.side is side) for side in Side)
        absent = dict.fromkeys(item for frames in sides for item in gaps(self.kind, frames))
        repeated = tuple(
            f"{side} still reused for several conditions"
            for side in self.captures
            if len(set(stills := tuple(frame.source for frame in matched if frame.side is side and not frame.crop and not frame.moving and frame.channel is None))) < len(stills)
        )
        return (f"{missing} unmatched images", *absent, *repeated) if missing else (*absent, *repeated)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COVERAGE]


def comparable(first: Frame, second: Frame, /) -> bool:
    """Compares native frames of the same size, physical span, angle and cadence."""

    def close(left: float | None, right: float | None, /) -> bool:
        return left is right if left is None or right is None else math.isclose(left, right, rel_tol=0.02)

    return (
        (first.columns, first.rows) == (second.columns, second.rows)
        and first.form is second.form
        and close(first.width, second.width)
        and close(first.elevation, second.elevation)
        and close(first.rate, second.rate)
    )


def continuous(frames: tuple[Frame, ...], /, *, seconds: float = 0.0, minimum: float = 0.0) -> bool:
    """Uses presentation timestamps, including the final frame's duration."""
    times = sorted(frame.time for frame in frames if frame.time is not None)
    rate = next((frame.rate for frame in frames if frame.rate is not None), None)
    return (
        rate is not None
        and rate >= minimum
        and len(times) == len(frames) >= max(2, round(seconds * rate))
        and len({frame.track for frame in frames}) == 1
        and len({frame.content for frame in frames}) > 1
        and all(frame.rate == rate for frame in frames)
        and all(abs((second - first) * rate - 1.0) <= 0.05 for first, second in pairwise(times))
    )


def covered(view: View, frames: tuple[Frame, ...], /) -> bool:
    """Requires independent full-sized locations or a continuous camera path at the native scale."""
    shot = view.shot
    direct = tuple(
        frame
        for frame in frames
        if frame.form is shot.form
        and frame.width is not None
        and min(frame.columns, frame.rows, frame.resolution or 0) >= shot.pixels
        and frame.elevation is not None
        and abs(math.radians(frame.elevation) - shot.elevation) <= math.radians(2)
    )
    match shot.seconds:
        case 0:
            stills = tuple(frame for frame in direct if not frame.moving and math.isclose(frame.width or 0.0, shot.across, rel_tol=0.02))
            return min(len({frame.place for frame in stills}), len({frame.origin or frame.source for frame in stills}), len({frame.content for frame in stills})) >= shot.seeds
        case _:
            ordered = sorted(direct, key=lambda frame: frame.time or 0.0)
            return (
                continuous(direct, seconds=shot.seconds, minimum=shot.rate)
                and math.isclose(ordered[0].width or 0.0, shot.across, rel_tol=0.02)
                and math.isclose(ordered[-1].width or 0.0, shot.closes or shot.across, rel_tol=0.02)
                and all((a.width or 0.0) >= (b.width or 0.0) for a, b in pairwise(ordered))
            )


def gaps(kind: Kind, frames: tuple[Frame, ...], /) -> tuple[str, ...]:
    """Identifies missing physical views, continuous tracks and settings of the given medium."""
    wholes = tuple(frame for frame in frames if not frame.crop)

    def track(setting: str, /) -> tuple[Frame, ...]:
        return tuple(frame for frame in wholes if frame.setting == setting and frame.moving)

    required: tuple[tuple[str, bool], ...]
    match kind:
        case Kind.MATERIAL:
            return tuple(
                f"{view}/{item}"
                for view in View
                for item in view.shot.lights or tuple(Channel)
                if not covered(view, tuple(frame for frame in wholes if frame.view is view and (frame.light or frame.channel) is item))
            )
        case Kind.SCENE:
            stills = tuple(frame for frame in wholes if not frame.moving and frame.setting in {"establishing", "subject"})
            hands = tuple(frame for frame in wholes if frame.view is View.HAND and covered(View.HAND, (frame,)))
            required = (
                ("10 s camera path", continuous(track("camera-path"), seconds=10)),
                ("five scene stills", min(len({frame.place for frame in stills}), len({frame.source for frame in stills})) >= 5),
                ("hand views of three subjects", min(len({frame.place for frame in hands}), len({frame.source for frame in hands})) >= 3),
            )
        case Kind.FILM | Kind.EFFECT:
            settings = ("skin", "gray-ramp", "point-light", "moving-edge") if kind is Kind.FILM else ("black", "gray", "white", "plate")
            return tuple(
                setting
                for setting in settings
                if not (
                    continuous(clip := track(setting), seconds=8 * (kind is Kind.FILM), minimum=60 * (kind is Kind.EFFECT))
                    and all(frame.columns >= STILL and min(frame.rows, frame.resolution or 0) >= 2160 for frame in clip)
                )
            )
        case Kind.PRINT | Kind.PATTERN:
            direct = tuple(frame for frame in wholes if (frame.resolution or 0) >= CROP)
            required = (
                *(
                    (name, any(frame.setting == name and math.isclose(frame.width or 0.0, view.shot.across, rel_tol=0.02) for frame in direct))
                    for name, view in (("10cm", View.HAND), ("1cm", View.LENS), ("1mm", View.PORE))
                ),
                ("sheet", any(frame.setting == "sheet" for frame in direct)),
                ("tilted", any(frame.setting == "tilted" and frame.elevation is not None and abs(frame.elevation) < 90 for frame in direct)),
                ("raking", any(frame.light is Light.RAKING for frame in direct)),
                ("3 by 3 repeat", kind is Kind.PRINT or any(frame.setting == "repeat" and frame.view is View.WALL for frame in direct)),
            )
        case Kind.INTERFACE:
            appearances = (f"{appearance}-{background}-{scale}x" for appearance, background, scale in product(("light", "dark"), ("plain", "busy"), (1, 2, 3)))
            return tuple(setting for setting in appearances if not continuous(track(setting)))
    return tuple(name for name, present in required if not present)


# --- [IMAGES]


def written(path: Path, codes: Codes, /) -> Outcome[Path]:
    """Writes an image without carrying metadata or an original filename into a judge packet."""
    image = OpenImageIO.ImageBuf(numpy.ascontiguousarray(codes))

    def encoded(stage: Path, /) -> None:
        match image.write(str(stage)):
            case True:
                return
            case False:
                raise OSError(image.geterror())

    return images.written(path, encoded)


def read(path: Path, /) -> Outcome[Codes]:
    """Reads an oriented RGB display image with straight alpha over neutral gray."""
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)

    def decoded(image: OpenImageIO.ImageInput, /) -> Outcome[Codes]:
        spec = image.spec()
        colors = tuple(channel for channel in range(spec.nchannels) if channel not in {spec.alpha_channel, spec.z_channel})
        match colors:
            case ():
                return Error(Fault.of(Reason.ABSENT, path, member="image color channels"))
            case _ if any(kind.basetype not in {OpenImageIO.UINT8, OpenImageIO.UINT16} for kind in spec.get_channelformats()):
                return Error(Fault.of(Reason.OUTSIDE, path, member="an 8 or 16 bit display image"))
            case _:
                channel = spec.alpha_channel
                pixels = image.read_image(0, 0, 0, spec.nchannels, OpenImageIO.FLOAT if channel >= 0 else OpenImageIO.UINT8)
        match pixels:
            case None:
                return Error(Fault.of(Reason.UNREADABLE, path, image.geterror()))
            case _:
                rgb = pixels[..., colors[:3]] if len(colors) >= 3 else numpy.repeat(pixels[..., colors[:1]], 3, -1)
        match channel:
            case -1:
                codes = numpy.asarray(rgb, numpy.uint8)
            case _:
                alpha = numpy.asarray(pixels[..., channel : channel + 1], numpy.float32)
                composited = srgb_eotf(numpy.asarray(rgb, numpy.float32)) * alpha + srgb_eotf(0.5) * (1.0 - alpha)
                codes = numpy.rint(255 * numpy.clip(srgb_oetf(composited), 0, 1)).astype(numpy.uint8)
        match spec.get_int_attribute("Orientation", 1):
            case 1:
                return Ok(codes)
            case orientation:
                held = OpenImageIO.ImageBuf(numpy.ascontiguousarray(codes))
                held.specmod().attribute("Orientation", orientation)
                shown = OpenImageIO.ImageBufAlgo.reorient(held).get_pixels(OpenImageIO.UINT8)
                return Ok(numpy.asarray(shown, numpy.uint8)) if shown is not None else Error(Fault.of(Reason.UNREADABLE, path, held.geterror()))

    return images.opened(path, decoded, options=Some(options))


# --- [COMPARISONS]


def publish(kit: Kit, /) -> Outcome[Kit]:
    """Writes stable pairs for a study and the private account of every frame."""
    pairs = tuple(paired(kit, numpy.random.default_rng(int(digest(kit.digest, kit.study), 16))))
    whole = msgspec.structs.replace(kit, pairs=pairs)

    def joined(pair: Pair, /) -> Outcome[Path]:
        def halves(held: tuple[Codes, ...], /) -> Outcome[Path]:
            left, right = (degraded(picture) if pair.role is Role.BAD and half is pair.made else picture for half, picture in zip(Half, held, strict=True))
            return written(whole.path(pair.file), numpy.concatenate((left, right), axis=1))

        target = whole.path(pair.file)
        return Ok(target) if target.is_file() else completed(read(kit.path(file)) for file in (pair.left, pair.right)).bind(halves)

    return completed(map(joined, pairs)).bind(lambda _: atomic_write(whole.folder / "kit.json", msgspec.json.encode(whole))).map(lambda _: whole)


def paired(kit: Kit, draw: numpy.random.Generator, /) -> Iterator[Pair]:
    """Mixes independent crops, swaps and reference controls without exposing their roles."""
    visible = tuple((own, real) for own, real in kit.matched if own.channel is None and own.content != real.content)
    crops = tuple(pair for pair in visible if pair[0].crop)
    native = tuple(pair for pair in crops if all((frame.resolution or 0) >= CROP for frame in pair))
    candidates = native or crops or visible

    def independent(pairs: tuple[tuple[Frame, Frame], ...], side: int, /) -> tuple[tuple[Frame, Frame], ...]:
        distinct = {pair[side].content: pair for pair in pairs}
        return tuple({(frame.source, frame.origin, frame.bounds, frame.time, frame.index): pair for pair in distinct.values() for frame in (pair[side],)}.values())

    unique = independent(independent(candidates, 0), 1)
    chosen = sorted((unique[index] for index in draw.permutation(len(unique))), key=lambda pair: pair[0].view is not None)[:BLIND]
    original = tuple((own.file, real.file, bool(draw.integers(2))) for own, real in chosen)
    blind = tuple((Role.BLIND, own, real, swapped, index) for index, (own, real, swapped) in enumerate(original))
    swapped = tuple((Role.EXCHANGED, own, real, not changed, index) for index, (own, real, changed) in enumerate(original))
    real = tuple(frame for _, frame in unique if kit.real_reference)
    similar = ((a, b) for a, b in combinations(real, 2) if (a.view, a.light, a.setting) == (b.view, b.light, b.setting) and comparable(a, b))
    controls = (*((Role.REAL, a.file, b.file, bool(draw.integers(2)), -1) for a, b in islice(similar, 2)), *((Role.BAD, frame.file, frame.file, bool(draw.integers(2)), -1) for frame in real[:1]))
    rounds = (*blind, *swapped, *controls)
    order = tuple(rounds[index] for index in draw.permutation(len(rounds)))
    names = {index: f"pair-{at:02}.png" for at, (role, _, _, _, index) in enumerate(order, 1) if role is Role.BLIND}
    return (
        Pair(
            file=f"pair-{at:02}.png",
            role=role,
            left=other if exchange else own,
            right=own if exchange else other,
            made=None if role is Role.REAL else Half.RIGHT if exchange else Half.LEFT,
            twin=names[index] if role is Role.EXCHANGED else "",
        )
        for at, (role, own, other, exchange, index) in enumerate(order, 1)
    )


def degraded(codes: Codes, /) -> Codes:
    """Applies coarse quantization and nearest-neighbor sampling for one graspable control."""
    block = codes[::6, ::6] // 32 * 32 + 16
    return numpy.asarray(numpy.repeat(numpy.repeat(block, 6, 0), 6, 1)[: codes.shape[0], : codes.shape[1]], dtype=numpy.uint8)


def marked(kit: Kit, frame: Frame, at: tuple[int, int], across: int, target: Path, /) -> Outcome[Path]:
    """Writes a diagnostic crop centered on a position in the named displayed picture."""

    def ringed(codes: Codes, /) -> Outcome[Path]:
        (x, y), reach = at, max(across // 2 + 8, 16)
        left, top, size = frame.region(x, y, max(CROP // 2, 2 * (reach + 8)))
        crop = codes[top : top + size, left : left + size].copy()
        rows, columns = numpy.ogrid[top : top + crop.shape[0], left : left + crop.shape[1]]
        crop[numpy.abs(numpy.hypot(columns - x, rows - y) - reach) < 1.5] = (255, 0, 255)
        return written(target, crop)

    return read(kit.path(frame.file)).bind(ringed)


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
