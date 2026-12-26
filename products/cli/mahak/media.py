"""Source image neighborhoods and continuous film evidence."""

from fractions import Fraction
from itertools import starmap
from pathlib import Path
import subprocess
import tempfile

from expression import Error, Ok
import msgspec
import OpenImageIO

from rasm.mahak import kits, patches
from rasm.mahak.evidence import Capture, digest, Pictures
from rasm.mahak.grading import CROP
from rasm.mahak.kits import BLIND, CACHE, Codes, read, written
from rasm.mahak.patches import Frame, Side
from rasm.mahak.subjects import FILMS
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.stores import RecordFile

# --- [TYPES] ----------------------------------------------------------------------------

type Views = tuple[tuple[Frame, Path], ...]


class _Stream(msgspec.Struct, frozen=True):
    avg_frame_rate: str

    @property
    def rate(self) -> float | None:
        """Average rate when the container supplies one."""
        match self.avg_frame_rate:
            case "0/0" | "0/1" | "N/A":
                return None
            case rate:
                return float(Fraction(rate))


class _Moment(msgspec.Struct, frozen=True):
    best_effort_timestamp_time: float


class _Probe(msgspec.Struct, frozen=True):
    streams: tuple[_Stream, ...]
    frames: tuple[_Moment, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


def capture_views(side: Side, pictures: Pictures, /) -> Outcome[tuple[str, Views]]:
    """Prepares the original captures once, independent of a study's crop selection."""
    files = dict.fromkeys(Path(capture.file) for capture in pictures.captures)
    try:
        content = {path: digest(path) for path in files}
        source = digest(*sorted(set(content.values())))
        runner = digest(Path(__file__), Path(kits.__file__), Path(patches.__file__), OpenImageIO.VERSION_STRING)

        def prepared(moment: Capture, /) -> Outcome[Views]:
            file = Path(moment.file)
            time = moment.index / moment.rate if moment.time is None and moment.index is not None and moment.rate is not None else moment.time
            frame = Frame(
                side=side,
                source=content[file],
                view=moment.view,
                light=moment.light,
                channel=moment.channel,
                place=moment.place,
                time=time,
                index=moment.index if time is None else None,
                width=moment.width,
                origin=moment.origin,
                elevation=moment.elevation,
                form=moment.form,
                setting=moment.setting,
                rate=moment.rate,
            )
            folder = CACHE / "views" / digest(runner, msgspec.json.encode(frame))
            record = RecordFile(path=folder / "frames.json", decoder=msgspec.json.Decoder(tuple[Frame, ...]))

            def still(codes: Codes, /) -> Outcome[Views]:
                height, width = codes.shape[:2]
                whole = msgspec.structs.replace(
                    frame, columns=width, rows=height, source_size=(width, height), bounds=(0, 0, width, height), source=digest(str(codes.shape), codes.tobytes()), resolution=min(width, height)
                )
                return written(folder / whole.file, codes).map(lambda path: ((whole, path),))

            def acquired() -> Outcome[Views]:
                views = decode_video(file, frame, folder) if file.suffix.lower() in FILMS else read(file).bind(still)
                return views.bind(lambda frames: record.written(tuple(frame for frame, _ in frames)).map(lambda _: frames))

            return record.found().bind(lambda found: found.map(lambda stored: Ok(tuple((item, folder / item.file) for item in stored))).default_with(acquired))

        return completed(map(prepared, pictures.captures)).map(lambda groups: (source, tuple(view for group in groups for view in group)))
    except OSError as error:
        return Error(Fault.of(Reason.UNREADABLE, pictures.name, error))


def neighborhoods(frame: Frame, path: Path, seed: int, /) -> Outcome[Views]:
    """Keeps native still crops with transforms into the original raster and physical specimen."""
    whole = ((frame, path),)
    match frame:
        case _ if frame.moving or frame.channel is not None or frame.crop:
            return Ok(whole)
        case Frame(view=None, source=""):
            return Ok(whole)
        case Frame(view=view) if view is not None and min(frame.columns, frame.rows) < 2 * CROP:
            return Ok(whole)
        case _:
            native = (frame.columns // CROP) * (frame.rows // CROP)
            windows = tuple(patches.windows(frame.columns, frame.rows, min(BLIND, native or 4), seed))
    folder = CACHE / "views" / digest(path.parent.name, frame.file, msgspec.json.encode(windows))

    def crop(nth: int, x: int, y: int, size: int, /) -> tuple[Frame, Path]:
        shown = frame.cropped(nth, x, y, size)
        return shown, folder / shown.file

    nearby = tuple(crop(nth, *window) for nth, window in enumerate(windows, 1))
    missing = tuple((file, window) for (_, file), window in zip(nearby, windows, strict=True) if not file.is_file())
    match missing:
        case ():
            return Ok(whole + nearby)
        case _:
            return read(path).bind(lambda pixels: completed(written(file, pixels[y : y + size, x : x + size]) for file, (x, y, size) in missing)).map(lambda _: whole + nearby)


def decode_video(file: Path, frame: Frame, folder: Path, /) -> Outcome[Views]:
    """Keeps every presented frame at native resolution and its presentation timestamp."""

    def called(*words: str) -> bytes:
        return subprocess.run(words, capture_output=True, check=True).stdout

    try:
        raw = called(
            "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_frames", "-show_streams", "-show_entries", "stream=avg_frame_rate:frame=best_effort_timestamp_time", "-of", "json", str(file)
        )
        probe = msgspec.json.decode(raw, type=_Probe, strict=False)
        (stream,) = probe.streams
        match probe.frames:
            case ():
                return Error(Fault.of(Reason.ABSENT, file, member="video frames"))
            case frames:
                offset = (frame.time or 0.0) - frames[0].best_effort_timestamp_time
        folder.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=folder) as decoded:
            called(
                "ffmpeg",
                "-v",
                "error",
                "-xerror",
                "-i",
                str(file),
                "-map",
                "0:v:0",
                "-map_metadata",
                "-1",
                "-fps_mode",
                "passthrough",
                "-pix_fmt",
                "rgb24",
                "-bitexact",
                str(Path(decoded, "%09d.png")),
            )

            def keep(moment: _Moment, image: Path, /) -> tuple[Frame, Path]:
                spec = OpenImageIO.ImageBuf(str(image)).spec()
                width, height = spec.width, spec.height
                held = msgspec.structs.replace(
                    frame,
                    time=offset + moment.best_effort_timestamp_time,
                    rate=stream.rate,
                    columns=width,
                    rows=height,
                    source_size=(width, height),
                    bounds=(0, 0, width, height),
                    resolution=min(width, height),
                )
                return held, image.replace(folder / held.file)

            return Ok(tuple(starmap(keep, zip(probe.frames, sorted(Path(decoded).iterdir()), strict=True))))
    except subprocess.CalledProcessError as error:
        return Error(Fault.of(Reason.UNREADABLE, file, error.stderr.decode(errors="replace").strip()[-800:]))
    except (OSError, ValueError, ZeroDivisionError, msgspec.DecodeError) as error:
        return Error(Fault.of(Reason.UNREADABLE, file, error))


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
