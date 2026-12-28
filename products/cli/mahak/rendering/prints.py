"""Print editions, plate images and stroke fields for the native press."""

from collections.abc import Callable, Mapping, Sequence
import copy
from functools import reduce
from pathlib import Path
import re
import tempfile
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.shaders import LIMITS, Shaders
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Lookup, Provenance, Route
from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.files.images import read_file
from rasm.rasters.lettering import Cartouches
from rasm.records.faults import combined, completed, Fault, keyed, named, Outcome, Reason
from rasm.records.fields import Finite, Name, Positive
from rasm.records.hashes import content_hash, file_hash
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

HOSTS: Final = tuple(map(Path(__file__).with_name, ("print.cpp", "print.metal")))
PROOF: Final = "imaging_print_proof"
"""Native record of a sheet, whose presets the listing states as constants that open with its name."""

# --- [TYPES] ----------------------------------------------------------------------------


class _Variant(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    edits: Mapping[str, object] = {}
    approved: bool = False


class Edition(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Stages of a print and edits for the sheets an edition varies."""

    formed: tuple[Mapping[str, object], ...] = ()
    weathered: tuple[Mapping[str, object], ...] = ()
    variants: Mapping[str, _Variant] = {}
    source: str = ""

    @property
    def stages(self) -> tuple[Mapping[str, object], ...]:
        """Pictures and impressions in order."""
        return self.formed + self.weathered

    def sheet(self, name: str, /) -> "Outcome[Edition]":
        """Applies the edits of one impression by stage name or number."""

        def changed(held: object, steps: Sequence[str], value: object, /) -> object:
            match held, steps:
                case _, []:
                    return value
                case {**members}, [step, *rest]:
                    return {**members, step: changed(members.get(step, {}), rest, value)}
                case [*rows], [step, *rest]:
                    index = next((at for at, row in enumerate(rows) if isinstance(row, Mapping) and row.get("name") == step), step)
                    nth = range(len(rows))[int(index)]
                    return [*rows[:nth], changed(rows[nth], rest, value), *rows[nth + 1 :]]
                case _:
                    raise ValueError(f"{'.'.join(steps)} goes into a value that holds nothing")

        def applied(variant: _Variant, /) -> "Outcome[Edition]":
            plain = msgspec.to_builtins(copy.replace(self, variants={}))
            try:
                return Ok(msgspec.convert(reduce(lambda held, edit: changed(held, re.findall(r"[^.\[\]]+", edit[0]), edit[1]), variant.edits.items(), plain), Edition))
            except (LookupError, ValueError, msgspec.ValidationError) as error:
                return Error(Fault.of(Reason.INVALID, f"variant {name}", error))

        return named("the list of variants", name, self.variants).bind(applied)


class Print(msgspec.Struct, frozen=True, kw_only=True):
    """An edition with the files of its press and the folder of its pictures."""

    document: Edition
    lookup: Lookup
    press: Callable[[], Outcome[Shaders]]

    def described(self, _medium: Medium, /) -> str:
        """States the stages and number of sheets."""
        stages = " + ".join("/".join(str(stage[key]) for key in ("stage", "base") if key in stage) for stage in self.document.stages)
        count = len(self.document.variants)
        return f"design of {stages}{f' on {count} sheets' if count > 1 else ''}"

    def shown(self, subject: str, /) -> Outcome[Mapping[str, Drawing]]:
        """Forms each sheet of the edition."""
        pieces = {name: self.document.sheet(name) for name in self.document.variants} or {"": Ok(self.document)}
        return combined(keyed(pieces.items()), self.press()).bind(lambda held, source: keyed((name, printed(copy.replace(self, document=piece), source, subject)) for name, piece in held.items()))


class Picture(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, tag="picture", tag_field="stage"):
    """The first picture sets the placement of all plates and screen fields.

    Width defaults to the sheet width. The corner defaults to centered. Both are in meters.
    Only the picture role converts to linear Rec.709.
    """

    file: Name
    role: Name = "picture"
    width: Positive | None = None
    corner: tuple[Finite, Finite] | None = None
    cartouches: Cartouches | None = None

    def placed(self, plane: NDArray[numpy.float16], sheet: tuple[float, float], /) -> tuple[tuple[float, float], tuple[float, float]]:
        """Meters it covers, and those from the middle of its sheet to its own."""
        rows, columns = plane.shape[:2]
        width = self.width or sheet[0]
        size = width, width * rows / columns
        left, top = self.corner or ((sheet[0] - size[0]) / 2.0, (sheet[1] - size[1]) / 2.0)
        return size, (left + (size[0] - sheet[0]) / 2.0, top + (size[1] - sheet[1]) / 2.0)

    def read(self, path: Path, /) -> Outcome[NDArray[numpy.float16]]:
        """Read a four-channel plate and apply any inscriptions."""
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        light = read_file(path, config).bind(lambda image: image.converted(config, REC709_SCENE) if self.role == "picture" else Ok(image))
        plane = light.map(lambda image: image.rgba().astype(numpy.float16))
        return plane.bind(self.cartouches.inscribed) if self.cartouches else plane


class Sheet(msgspec.Struct, frozen=True, kw_only=True):
    """One impression with one-based references to the sheet beneath it and the print on its back."""

    look: Mapping[str, object]
    pictures: tuple[Picture, ...]
    strokes: tuple[Mapping[str, object], ...]
    size: tuple[float, float]
    impression: int
    beneath: int
    back: int

    def row(self, at: int, planes: tuple[NDArray[numpy.float16], ...], /) -> str:
        """Writes it as the program reads it."""
        size, place = self.pictures[0].placed(planes[0], self.size) if self.pictures else (self.size, (0.0, 0.0))
        pictures = ", ".join(f'{{imaging_print_role_{picture.role}, "{picture.role}{at}", {plane.shape[1]}, {plane.shape[0]}}}' for picture, plane in zip(self.pictures, planes, strict=True))
        strokes = ", ".join(f"imaging_warp_stroke_sheet{at}_stroke{index}" for index in range(len(self.strokes)))
        placed = f".size = {{{size[0]}F, {size[1]}F}}, .place = {{{place[0]}F, {place[1]}F}}, .impression = {self.impression}, .beneath = {self.beneath}, .back = {self.back}"
        return f"{{.proof = &{PROOF}_sheet{at}, .pictures = {{{pictures}}}, .strokes = {{{strokes}}}, {placed}}}"


# --- [OPERATIONS] -----------------------------------------------------------------------


def printed(design: Print, source: Shaders, subject: str, /) -> Outcome[Drawing]:
    """Resolves a design of a print into what a worker forms its sheet from, or what the design leaves out, misspells or names no picture for."""
    try:
        held = sheets(design.document.stages)
    except (ValueError, msgspec.ValidationError) as error:
        return Error(Fault.of(Reason.INVALID, subject, error))

    def looks() -> Outcome[str]:
        """Has the native library resolve every look into constants."""
        with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
            header, out = Path(scratch, "design.h"), Path(scratch, "looks.h")
            header.write_bytes(b'#include "graphics/imaging/print/proof.h"\n#include "graphics/imaging/warping/strokes.h"\n')
            strokes = {f"sheet{at}_stroke{index}": stroke for at, sheet in enumerate(held) for index, stroke in enumerate(sheet.strokes)}
            header.with_suffix(".json").write_bytes(msgspec.json.encode({PROOF: {f"sheet{at}": sheet.look for at, sheet in enumerate(held)}, "imaging_warp_stroke": strokes}))
            return source.listed(out, header).map(lambda _: re.sub(r"^#(?:pragma|include) .*\n", "", out.read_text(encoding="utf-8"), flags=re.MULTILINE))

    def given(picture: Picture, /) -> Outcome[tuple[str, NDArray[numpy.float16]]]:
        return design.lookup.found(picture.file).bind(lambda path: combined(file_hash(path), picture.read(path)).map(lambda digest, plane: (f"{picture.file} {digest.hex()[:12]}", plane)))

    def drawing(listing: bytes, stated: str, limits: bytes, read: tuple[tuple[tuple[str, NDArray[numpy.float16]], ...], ...], /) -> Drawing:
        library = {**reached, LIMITS: limits}
        planes = tuple(tuple(plane for _, plane in pictures) for pictures in read)
        rows = ", ".join(sheet.row(at, own) for at, (sheet, own) in enumerate(zip(held, planes, strict=True)))
        files = {
            **library,
            **{f"{picture.role}{at}": plane.tobytes() for at, (sheet, own) in enumerate(zip(held, planes, strict=True)) for picture, plane in zip(sheet.pictures, own, strict=True)},
            **{host.name: host.read_bytes() for host in HOSTS},
            "build.sh": Path(__file__).with_name("print.sh").read_bytes(),
            "job.h": f"{stated}const Sheet sheets[] = {{{rows}}};\n".encode(),
            "units.txt": "".join(f"{unit}\n" for unit in (*(host.name for host in HOSTS), *library) if Path(unit).suffix in {".cpp", ".metal"}).encode(),
            "listing.json": listing,
        }
        name, pictures = content_hash(Drawing, files).hex(), ", ".join(dict.fromkeys(told for own in read for told, _ in own))
        origin = Provenance(
            route=Route.CPU,
            producer="imaging_print_plan",
            revision=source.revision or name,
            specimen=subject,
            input=msgspec.json.encode(design.document).decode(),
            settings={"pictures": pictures} if pictures else {},
        )
        return Drawing(name=name, provenance=origin, files=files, bounds=held[-1].size)

    reached = {name: content for host in HOSTS for name, content in source.sources(host).items()}
    return combined(source.channels, looks(), source.limits(reached), completed(completed(map(given, sheet.pictures)) for sheet in held)).map(drawing)


def sheets(stages: Sequence[Mapping[str, object]], before: tuple[Sheet, ...] = (), face: tuple[float, float] | None = None, /) -> tuple[Sheet, ...]:
    """Use the front paper and dimensions for the reverse.

    Returns:
        Sheets in press order, each after its support and reverse.

    Raises:
        ValueError: A sheet lacks a single print stage or its paper size.
    """

    def named(key: str, held: tuple[Sheet, ...], size: tuple[float, float] | None = None, /) -> tuple[Sheet, ...]:
        return sheets(msgspec.convert(look[key], tuple[dict[str, object], ...]), held, size) if key in look else held

    match grouped((msgspec.convert(stage.get("stage"), str), stage) for stage in stages):
        case {"print": ({"stage": _, **look},), **inputs} if inputs.keys() <= {"picture", "stroke"}:
            pictures = msgspec.convert(inputs.get("picture", ()), tuple[Picture, ...])
            strokes = tuple(msgspec.convert(stage.get("stroke"), dict[str, object]) for stage in inputs.get("stroke", ()))
        case _:
            raise ValueError("a print takes pictures, strokes and exactly one print stage")
    match look, face:
        case {"sheet": {"paper": {"size": [float() | int() as across, float() | int() as down]}}}, None:
            sheet, size = look["sheet"], (float(across), float(down))
        case _, (across, down) if "sheet" not in look:
            sheet, size = {"base": "flat", "paper": {"size": (across, down)}}, (across, down)
        case _:
            raise ValueError("a print states the size of its paper, sheet.paper.size as [width, height] in meters, and what is printed on its back takes that paper")
    under = named("on", before)
    behind = named("back", under, size)
    return (
        *behind,
        Sheet(
            look={**{key: value for key, value in look.items() if key not in {"on", "back", "impression"}}, "sheet": sheet},
            pictures=pictures,
            strokes=strokes,
            size=size,
            impression=msgspec.convert(look.get("impression", 0), int),
            beneath=len(under) if "on" in look else 0,
            back=len(behind) if "back" in look else 0,
        ),
    )
