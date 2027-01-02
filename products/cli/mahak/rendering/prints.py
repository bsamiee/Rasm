"""Edit an edition and lay its pictures and strokes on the sheets of a print."""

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
from rasm.mahak.rendering.press import PressSource
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Lookup, Provenance, Route
from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.files.images import read_file
from rasm.rasters.lettering import Cartouches
from rasm.records.faults import combined, completed, Fault, keyed, named, Outcome, Reason
from rasm.records.fields import Finite, Identifier, Name, Positive
from rasm.records.hashes import content_hash, file_hash
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_PROOF: Final = "imaging_print_proof"
_PRINT_ROLES: Final = {role: index for index, role in enumerate(("picture", "artwork", "toner"))}

# --- [TYPES] ----------------------------------------------------------------------------


class _Variant(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    edits: Mapping[str, object] = {}
    approved: bool = False


class Edition(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Print design stages and optional per-sheet variant edits."""

    formed: tuple[Mapping[str, object], ...] = ()
    weathered: tuple[Mapping[str, object], ...] = ()
    variants: Mapping[str, _Variant] = {}
    source: str = ""

    @property
    def stages(self) -> tuple[Mapping[str, object], ...]:
        """All print stages in authored order."""
        return self.formed + self.weathered

    def select_variant(self, name: str, /) -> "Outcome[Edition]":
        """Edits run in declaration order. A selected edition has no remaining variants."""

        def patch(held: object, steps: Sequence[str], value: object, /) -> object:
            match held, steps:
                case _, []:
                    return value
                case {**members}, [step, *rest]:
                    return {**members, step: patch(members.get(step, {}), rest, value)}
                case [*rows], [step, *rest]:
                    index = next((at for at, row in enumerate(rows) if isinstance(row, Mapping) and row.get("name") == step), step)
                    nth = range(len(rows))[int(index)]
                    return [*rows[:nth], patch(rows[nth], rest, value), *rows[nth + 1 :]]
                case _:
                    raise ValueError(f"{'.'.join(steps)} goes into a value that holds nothing")

        def apply(variant: _Variant, /) -> "Outcome[Edition]":
            plain = msgspec.to_builtins(copy.replace(self, variants={}))
            try:
                return Ok(msgspec.convert(reduce(lambda held, edit: patch(held, re.findall(r"[^.\[\]]+", edit[0]), edit[1]), variant.edits.items(), plain), Edition))
            except (LookupError, ValueError, msgspec.ValidationError) as error:
                return Error(Fault.of(Reason.INVALID, f"variant {name}", error))

        return named("the list of variants", name, self.variants).bind(apply)


class PrintDesign(msgspec.Struct, frozen=True, kw_only=True):
    """Print edition paired with its file lookup and lazy native press source."""

    document: Edition
    lookup: Lookup
    press: Callable[[], Outcome[PressSource]]

    def describe(self, _medium: Medium, /) -> str:
        """Formed stages precede weathering in the study plan."""
        stages = " + ".join("/".join(str(stage[key]) for key in ("stage", "base") if key in stage) for stage in self.document.stages)
        count = len(self.document.variants)
        return f"design of {stages}{f' on {count} sheets' if count > 1 else ''}"

    def load(self, subject: str, /) -> Outcome[Mapping[str, Drawing]]:
        """One drawing per variant, or one unnamed drawing for the edition."""
        pieces = {name: self.document.select_variant(name) for name in self.document.variants} or {"": Ok(self.document)}
        return combined(keyed(pieces.items()), self.press()).bind(lambda held, source: keyed((name, _impression(copy.replace(self, document=piece), source, subject)) for name, piece in held.items()))


class _Plate(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, tag="picture", tag_field="stage"):
    file: Name
    role: Identifier = "picture"
    width: Positive | None = None
    corner: tuple[Finite, Finite] | None = None
    cartouches: Cartouches | None = None

    def placement(self, plane: NDArray[numpy.float16], sheet: tuple[float, float], /) -> tuple[tuple[float, float], tuple[float, float]]:
        rows, columns = plane.shape[:2]
        width = self.width or sheet[0]
        size = width, width * rows / columns
        left, top = self.corner or ((sheet[0] - size[0]) / 2.0, (sheet[1] - size[1]) / 2.0)
        return size, (left + (size[0] - sheet[0]) / 2.0, top + (size[1] - sheet[1]) / 2.0)

    def read(self, path: Path, /) -> Outcome[NDArray[numpy.float16]]:
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        light = read_file(path, config).bind(lambda image: image.converted(config, REC709_SCENE) if self.role == "picture" else Ok(image))
        plane = light.map(lambda image: image.rgba().astype(numpy.float16))
        return plane.bind(self.cartouches.inscribed) if self.cartouches else plane


class _Sheet(msgspec.Struct, frozen=True, kw_only=True):
    look: Mapping[str, object]
    pictures: tuple[_Plate, ...]
    strokes: tuple[Mapping[str, object], ...]
    size: tuple[float, float]
    impression: int
    beneath: int
    back: int

    def c_initializer(self, at: int, planes: tuple[NDArray[numpy.float16], ...], /) -> str:
        primary = min(range(len(self.pictures)), key=lambda i: _PRINT_ROLES.get(self.pictures[i].role, len(_PRINT_ROLES)), default=0)
        size, place = self.pictures[primary].placement(planes[primary], self.size) if self.pictures else (self.size, (0.0, 0.0))
        pictures = ", ".join(f'{{imaging_print_role_{picture.role}, "{picture.role}{at}", {plane.shape[1]}, {plane.shape[0]}}}' for picture, plane in zip(self.pictures, planes, strict=True))
        strokes = ", ".join(f"imaging_warp_stroke_sheet{at}_stroke{index}" for index in range(len(self.strokes)))
        placed = f".size = {{{size[0]}F, {size[1]}F}}, .place = {{{place[0]}F, {place[1]}F}}, .impression = {self.impression}, .beneath = {self.beneath}, .back = {self.back}"
        return f"{{.proof = {_PROOF}_sheet{at}, .pictures = {{{pictures}}}, .primary = {primary}, .strokes = {{{strokes}}}, {placed}}}"


# --- [OPERATIONS] -----------------------------------------------------------------------


def _impression(design: PrintDesign, source: PressSource, subject: str, /) -> Outcome[Drawing]:
    try:
        held = _sheets(design.document.stages)
    except (ValueError, msgspec.ValidationError) as error:
        return Error(Fault.of(Reason.INVALID, subject, error))

    def emit_presets() -> Outcome[bytes]:
        with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
            header, out = Path(scratch, "design.h"), Path(scratch, "looks.h")
            header.write_bytes(b'#include "graphics/imaging/print/proof.h"\n#include "graphics/imaging/warping/strokes.h"\n')
            strokes = {f"sheet{at}_stroke{index}": stroke for at, sheet in enumerate(held) for index, stroke in enumerate(sheet.strokes)}
            header.with_suffix(".json").write_bytes(msgspec.json.encode({_PROOF: {f"sheet{at}": sheet.look for at, sheet in enumerate(held)}, "imaging_warp_stroke": strokes}))
            return source.listing(out, header).map(lambda stated: re.sub(rb"^#(?:pragma|include) .*\n", b"", stated.partition(b"\n#define ")[0], flags=re.MULTILINE))

    def load_image(picture: _Plate, /) -> Outcome[tuple[str, NDArray[numpy.float16]]]:
        return design.lookup.locate(picture.file).bind(lambda path: combined(file_hash(path), picture.read(path)).map(lambda digest, plane: (f"{picture.file} {digest.hex()[:12]}", plane)))

    def drawing(stated: bytes, read: tuple[tuple[tuple[str, NDArray[numpy.float16]], ...], ...], /) -> Drawing:
        sheets = tuple(zip(held, (tuple(plane for _, plane in pictures) for pictures in read), strict=True))
        rows = ", ".join(sheet.c_initializer(at, own) for at, (sheet, own) in enumerate(sheets))
        units = {
            **source.files,
            "edition.cpp": b'#include "print.hxx"\n' + stated + f"\nnamespace printing {{\nconst Sheet edition[] = {{{rows}}};\nconst std::span<const Sheet> sheets{{edition}};\n}}\n".encode(),
        }
        files = {
            **units,
            "units.txt": "".join(f"{name}\n" for name in sorted(units) if name.endswith((".cpp", ".metal"))).encode(),
            **{f"{picture.role}{at}": plane.tobytes() for at, (sheet, own) in enumerate(sheets) for picture, plane in zip(sheet.pictures, own, strict=True)},
        }
        name, pictures = content_hash(Drawing, files).hex(), ", ".join(dict.fromkeys(label for own in read for label, _ in own))
        origin = Provenance(
            route=Route.CPU,
            producer="imaging_print_plan",
            revision=source.revision or name,
            specimen=subject,
            input=msgspec.json.encode(design.document).decode(),
            settings={"pictures": pictures} if pictures else {},
        )
        return Drawing(name=name, provenance=origin, files=files, bounds=held[-1].size)

    pictures = completed(completed(map(load_image, sheet.pictures)) for sheet in held)
    try:
        presets = emit_presets()
    except OSError as error:
        return Error(Fault.of(Reason.UNWRITABLE, source.folder, error))
    return combined(presets, pictures).map(drawing)


def _sheets(stages: Sequence[Mapping[str, object]], before: tuple[_Sheet, ...] = (), face: tuple[float, float] | None = None, /) -> tuple[_Sheet, ...]:
    def parse_nested(key: str, held: tuple[_Sheet, ...], size: tuple[float, float] | None = None, /) -> tuple[_Sheet, ...]:
        return _sheets(msgspec.convert(look[key], tuple[dict[str, object], ...]), held, size) if key in look else ()

    match grouped((msgspec.convert(stage.get("stage"), str), stage) for stage in stages):
        case {"print": ({"stage": _, **look},), **inputs} if inputs.keys() <= {"picture", "stroke"}:
            pictures = msgspec.convert(inputs.get("picture", ()), tuple[_Plate, ...])
            strokes = tuple(msgspec.convert(stage.get("stroke"), dict[str, object]) for stage in inputs.get("stroke", ()))
        case _:
            raise ValueError("a print takes pictures, strokes and exactly one print stage")
    match look, face:
        case {"sheet": {"paper": {"size": dimensions}}}, None:
            sheet, size = look["sheet"], msgspec.convert(dimensions, tuple[Positive, Positive])
        case _, (_, _) if "sheet" not in look:
            sheet, size = {"base": "flat", "paper": {"size": face}}, face
        case _:
            raise ValueError("a print states the size of its paper, sheet.paper.size as [width, height] in meters, and what is printed on its back takes that paper")
    under = parse_nested("on", before)
    behind = parse_nested("back", under or before, size)
    return (
        *(behind or under or before),
        _Sheet(
            look={**{key: value for key, value in look.items() if key not in {"on", "back", "impression"}}, "sheet": sheet},
            pictures=pictures,
            strokes=strokes,
            size=size,
            impression=msgspec.convert(look.get("impression", 0), int),
            beneath=len(under),
            back=len(behind),
        ),
    )
