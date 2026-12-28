"""Prints as surfaces ready to draw: each sheet a look of the native print library, with the pictures its plates are made from."""

from collections.abc import Mapping, Sequence
from functools import partial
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
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.sources import Provenance, Route
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.fields import Finite, Name, Positive
from rasm.records.hashes import content_hash

# --- [VALUES] ---------------------------------------------------------------------------

HERE: Final = Path(__file__).parent
HOSTS: Final = HERE / "print.cpp", HERE / "print.metal"

# --- [TYPES] ----------------------------------------------------------------------------

type Pixels = NDArray[numpy.float16]


class Picture(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, tag="picture", tag_field="stage"):
    """A picture the press is given, over the part of the sheet it is printed on.

    `width` is the meters it covers, the whole sheet when left out, and `corner` those from the sheet's top left to its own,
    which centers it when left out. Any other `role` of the print library lies over the same part: `artwork` for plates
    drawn by hand, `strokes`, `form` or `bends` for the way a screen runs. Those hold numbers as they stand, and what is printed is color.
    """

    file: Name
    role: Name = "picture"
    width: Positive | None = None
    corner: tuple[Finite, Finite] | None = None

    def placed(self, plane: Pixels, sheet: tuple[float, float], /) -> tuple[tuple[float, float], tuple[float, float]]:
        """Meters it covers, and those from the middle of its sheet to its own."""
        rows, columns = plane.shape[:2]
        width = self.width or sheet[0]
        size = width, width * rows / columns
        left, top = self.corner or ((sheet[0] - size[0]) / 2.0, (sheet[1] - size[1]) / 2.0)
        return size, (left + (size[0] - sheet[0]) / 2.0, top + (size[1] - sheet[1]) / 2.0)


class Sheet(msgspec.Struct, frozen=True, kw_only=True):
    """A printed sheet: a look of `Print_proof`, its size in meters, its number in the edition, and the places of the sheet it lies on and of the print on its back in a design, counted from 1."""

    look: Mapping[str, object]
    pictures: tuple[Picture, ...]
    size: tuple[float, float]
    impression: int
    beneath: int
    back: int

    def row(self, at: int, planes: tuple[Pixels, ...], /) -> str:
        """Writes it as the program reads it."""
        size, place = self.pictures[0].placed(planes[0], self.size) if self.pictures else (self.size, (0.0, 0.0))
        pictures = ", ".join(f'{{imaging_print_role_{picture.role}, "{picture.role}{at}", {plane.shape[1]}, {plane.shape[0]}}}' for picture, plane in zip(self.pictures, planes, strict=True))
        placed = f".size = {{{size[0]}F, {size[1]}F}}, .place = {{{place[0]}F, {place[1]}F}}, .impression = {self.impression}, .beneath = {self.beneath}, .back = {self.back}"
        return f"{{.proof = &print_proof_sheet{at}, .pictures = {{{pictures}}}, {placed}}}"


# --- [OPERATIONS] -----------------------------------------------------------------------


def printed(design: Design, source: Shaders, subject: str, /) -> Outcome[Drawing]:
    """Resolves a design of a print into what a worker forms its sheet from, which names all its pixels follow from.

    Returns:
        The sheet with its bounds, or what the design leaves out, misspells or names no picture for.
    """
    try:
        held = sheets(design.document.stages)
    except (ValueError, msgspec.ValidationError) as error:
        return Error(Fault.of(Reason.INVALID, subject, error))

    def drawing(listing: bytes, looks: str, planes: tuple[tuple[Pixels, ...], ...], /) -> Drawing:
        library = {name: content for host in HOSTS for name, content in source.sources(host).items()}
        units = (*(host.name for host in HOSTS), *(name for name in library if Path(name).suffix in {".cpp", ".metal"}))
        files = {
            **library,
            **{f"{picture.role}{at}": plane.tobytes() for at, (sheet, given) in enumerate(zip(held, planes, strict=True)) for picture, plane in zip(sheet.pictures, given, strict=True)},
            **{host.name: host.read_bytes() for host in HOSTS},
            "build.sh": (HERE / "print.sh").read_bytes(),
            "job.h": f"{looks}const Sheet sheets[] = {{{', '.join(sheet.row(at, given) for at, (sheet, given) in enumerate(zip(held, planes, strict=True)))}}};\n".encode(),
            "units.txt": "".join(f"{unit}\n" for unit in units).encode(),
            "listing.json": listing,
        }
        name = content_hash(Drawing, files).hex()
        origin = Provenance(route=Route.CPU, producer="imaging_print_plan", revision=source.revision or name, specimen=subject, input=msgspec.json.encode(design.document).decode())
        return Drawing(name=name, provenance=origin, files=files, bounds=held[-1].size)

    planes = completed(completed(map(partial(pixels, design), sheet.pictures)) for sheet in held)
    return combined(source.channels, stated(held, source), planes).map(drawing)


def sheets(stages: Sequence[Mapping[str, object]], before: tuple[Sheet, ...] = (), face: tuple[float, float] | None = None, /) -> tuple[Sheet, ...]:
    """Reads the pictures and the one print of a design, after the sheets it names: `on` holds the design of the sheet it lies on, `back` that of what is printed on its other side.

    Args:
        stages: Pictures, then the print they are made into.
        before: Sheets already read.
        face: Size of the sheet a print is the back of, which has that sheet's paper.

    Returns:
        The sheets already read, then those this design needs, the print itself last.

    Raises:
        ValueError: The stages are no single print, or its paper has no size.
    """

    def named(key: str, held: tuple[Sheet, ...], size: tuple[float, float] | None = None, /) -> tuple[Sheet, ...]:
        return sheets(msgspec.convert(look[key], tuple[dict[str, object], ...]), held, size) if key in look else held

    pictures = msgspec.convert(tuple(stage for stage in stages if stage.get("stage") == "picture"), tuple[Picture, ...])
    match tuple(stage for stage in stages if stage.get("stage") != "picture"):
        case ({"stage": "print", **look},):
            pass
        case _:
            raise ValueError("a print is its pictures and one stage named print")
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
            size=size,
            impression=msgspec.convert(look.get("impression", 0), int),
            beneath=len(under) if "on" in look else 0,
            back=len(behind) if "back" in look else 0,
        ),
    )


def stated(held: tuple[Sheet, ...], source: Shaders, /) -> Outcome[str]:
    """Has the native library resolve every look into constants, or tell what it finds wrong with one."""
    with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
        design, looks = Path(scratch, "design.h"), Path(scratch, "looks.h")
        design.write_bytes(b'#include "graphics/imaging/print/proof.h"\n')
        design.with_suffix(".json").write_bytes(msgspec.json.encode({"Print_proof": {f"sheet{at}": sheet.look for at, sheet in enumerate(held)}}))
        return source.run("bash", source.lister, looks, ".", design).map(lambda _: re.sub(r"^#(?:pragma|include) .*\n", "", looks.read_text(encoding="utf-8"), flags=re.MULTILINE))


def pixels(design: Design, picture: Picture, /) -> Outcome[Pixels]:
    """Reads a picture as four channels, one to be printed as linear Rec.709 over its coverage."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")

    def linear(image: ImageFile, /) -> Outcome[ImageFile]:
        return space_processor(config, image.colorspace, REC709_SCENE).map(lambda convert: image.transformed(convert, REC709_SCENE))

    held = design.lookup.found(picture.file).bind(lambda path: read_file(path, config))
    return held.bind(linear if picture.role == "picture" else Ok).map(lambda image: image.rgba().astype(numpy.float16))
