"""Prints as surfaces ready to draw: the pictures, plates, press and sheet a design states, over the records and presets of the native print library."""

from collections.abc import Iterator, Mapping
from functools import partial
from itertools import chain
from pathlib import Path
import re
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.subjects.captures import Provenance, Route
from rasm.mahak.subjects.designs import Design
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.fields import Finite, Name, Positive
from rasm.records.hashes import content_hash

# --- [VALUES] ---------------------------------------------------------------------------

HERE: Final = Path(__file__).parent
WORD: Final = re.compile(r"[A-Za-z_]\w*(?:\[\d+\])?")

# --- [TYPES] ----------------------------------------------------------------------------

type Pixels = NDArray[numpy.float16]


class Picture(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, tag="picture", tag_field="stage"):
    """A picture the press is given, over the part of the sheet it is printed on.

    `width` is the meters it covers, the whole sheet when left out, and `corner` those from the sheet's top left to its own,
    which centers it when left out. Any other `role` of the print library lies over the same part: `artwork` for plates
    drawn by hand, `bends` or `form` for the way a screen runs. Those hold numbers as they stand, and what is printed is color.
    """

    file: Name
    role: Name = "picture"
    width: Positive | None = None
    corner: tuple[Finite, Finite] | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def printed(design: Design, source: Shaders, subject: str, /) -> Outcome[Drawing]:
    """Resolves a design of a print into what a worker builds its sheet from, which names all its pixels follow from.

    Its stages are the pictures, then records of the print library by name: `print_process`, `print_plates`,
    `print_head`, `viewing_lamp`, `paper_sheet` with its size in meters, `paper_folds` and the other rows of a sheet.

    Returns:
        The sheet with its bounds, or what the design leaves out, misspells or names no picture for.
    """
    records = tuple(stage for stage in design.document.stages if stage.get("stage") != "picture")
    match tuple(stage.get("size") for stage in records if stage.get("stage") == "paper_sheet"):
        case ([float() | int() as across, float() | int() as down],) if min(across, down) > 0.0:
            sheet = float(across), float(down)
        case _:
            return Error(Fault.of(Reason.UNMET, subject, member="one stage paper_sheet with its size, [width, height] in meters"))

    def drawing(pictures: tuple[Picture, ...], listing: bytes, planes: tuple[Pixels, ...], /) -> Outcome[Drawing]:
        try:
            job = written(records, pictures, planes, sheet)
        except ValueError as error:
            return Error(Fault.of(Reason.INVALID, subject, error))
        library = source.sources(HERE / "print.cpp")
        units = ("print.cpp", *(name for name in library if Path(name).suffix in {".cpp", ".metal"}))
        files = {
            **library,
            **{picture.role: plane.tobytes() for picture, plane in zip(pictures, planes, strict=True)},
            "print.cpp": (HERE / "print.cpp").read_bytes(),
            "build.sh": (HERE / "print.sh").read_bytes(),
            "job.h": job.encode(),
            "units.txt": "".join(f"{unit}\n" for unit in units).encode(),
            "listing.json": listing,
        }
        name = content_hash(Drawing, files).hex()
        origin = Provenance(route=Route.CPU, producer="imaging_print_plan", revision=source.revision or name, specimen=subject, input=msgspec.json.encode(design.document).decode())
        return Ok(Drawing(name=name, provenance=origin, files=files, bounds=sheet))

    try:
        pictures = msgspec.convert(tuple(stage for stage in design.document.stages if stage.get("stage") == "picture"), tuple[Picture, ...])
    except msgspec.ValidationError as error:
        return Error(Fault.of(Reason.INVALID, subject, error))
    return combined(source.channels, completed(map(partial(pixels, design), pictures))).bind(partial(drawing, pictures))


def pixels(design: Design, picture: Picture, /) -> Outcome[Pixels]:
    """Reads a picture as four channels, one to be printed as linear Rec.709 over its coverage."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")

    def linear(image: ImageFile, /) -> Outcome[ImageFile]:
        return space_processor(config, image.colorspace, REC709_SCENE).map(lambda convert: image.transformed(convert, REC709_SCENE))

    held = design.picture(picture.file).bind(lambda path: read_file(path, config))
    return held.bind(linear if picture.role == "picture" else Ok).map(lambda image: image.rgba().astype(numpy.float16))


# --- [RECORDS]


def written(records: tuple[Mapping[str, object], ...], pictures: tuple[Picture, ...], planes: tuple[Pixels, ...], sheet: tuple[float, float], /) -> str:
    """Writes the function that fills the records of a job in the order a design states them. Plates come with the process they belong to unless a stage states them."""
    bases = tuple({"stage": "print_plates", "base": stage["base"]} for stage in records if stage.get("stage") == "print_process" and "base" in stage)
    plates = () if any(stage.get("stage") == "print_plates" for stage in records) else bases
    given = (f'job.pictures.push_back({{print_role_{picture.role}, "{picture.role}", {plane.shape[1]}, {plane.shape[0]}}});' for picture, plane in zip(pictures, planes, strict=True))
    stages = chain.from_iterable(staged(stage) for stage in (*plates, *records))
    size, place = placed(pictures[0], planes[0], sheet) if pictures else (sheet, (0.0, 0.0))
    lines = (*given, *stages, *stated("job.print_process", {"size": size, "place": place}))
    return "\n    ".join(("auto stated(Job& job) -> void {", *lines)) + "\n}\n"


def placed(picture: Picture, plane: Pixels, sheet: tuple[float, float], /) -> tuple[tuple[float, float], tuple[float, float]]:
    """Meters a picture covers, and those from the middle of its sheet to its own."""
    rows, columns = plane.shape[:2]
    width = picture.width or sheet[0]
    size = width, width * rows / columns
    left, top = picture.corner or ((sheet[0] - size[0]) / 2.0, (sheet[1] - size[1]) / 2.0)
    return size, (left + (size[0] - sheet[0]) / 2.0, top + (size[1] - sheet[1]) / 2.0)


def staged(stage: Mapping[str, object], /) -> Iterator[str]:
    """Writes a stage over the record of its name, its `base` a preset of that record by what stands behind the name.

    Returns:
        One statement for each value it states.

    Raises:
        ValueError: The stage has no name.
    """
    match stage:
        case {"stage": str(name), **members}:
            return stated(f"job.{_named(name)}", {key: f"{name}_{value}" if key == "base" else value for key, value in members.items()})
        case _:
            raise ValueError(f"{dict(stage)} names no stage")


def stated(place: str, value: object, /) -> Iterator[str]:
    """Writes a value where it goes in a job.

    A word is a preset, a choice or a measured spectrum of the print library by its full name. A list of numbers fills a
    vector or a table. An object takes its `base` first and then changes the members it states, a number standing
    for a row of a list, in print order from 0.

    Yields:
        One statement for each value, a base ahead of what changes it.

    Raises:
        ValueError: The value is none of these.
    """
    match value:
        case bool() | int() | float():
            yield f"state({place}, {float(value) if isinstance(value, float) else int(value)});"
        case str() if WORD.fullmatch(value):
            yield f"state({place}, {value});"
        case [*numbers] if numbers and all(isinstance(number, int | float) for number in numbers):
            yield f"state({place}, {{{', '.join(map(str, numbers))}}});"
        case {**members}:
            yield from stated(place, members["base"]) if "base" in members else ()
            for key, held in members.items():
                yield from () if key == "base" else stated(f"row({place}, {key})" if key.isdecimal() else f"{place}.{_named(key)}", held)
        case _:
            raise ValueError(f"{place} takes a number, a list of numbers, a name of the print library or an object of them, not {value!r}")


def _named(word: object, /) -> str:
    match word:
        case str() if word.isascii() and word.isidentifier():
            return word
        case _:
            raise ValueError(f"{word!r} names no member of a record")
