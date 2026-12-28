"""Print editions, plate images, stroke fields, and native press source packaging."""

from collections.abc import Callable, Iterable, Iterator, Mapping, Sequence
from contextlib import ExitStack
import copy
from functools import cached_property, partial, reduce
import io
from itertools import chain
from pathlib import Path
import re
import shutil
import tarfile
import tempfile
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.workers import run_command
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Lookup, Provenance, Route
from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.files.images import read_file
from rasm.rasters.lettering import Cartouches
from rasm.records.faults import combined, completed, Fault, keyed, named, Outcome, Reason
from rasm.records.fields import Finite, Name, Positive
from rasm.records.hashes import content_hash, file_hash
from rasm.records.iterables import grouped, reachable

# --- [VALUES] ---------------------------------------------------------------------------

_HOSTS: Final = tuple(map(Path(__file__).with_name, ("print.cpp", "print.metal")))
_PROOF: Final = "imaging_print_proof"
_EMULATION: Final = Path("graphics/emulation")
_LIMITS: Final = "limits.cpp"

# --- [TYPES] ----------------------------------------------------------------------------

# --- [SOURCES]


class PressSource(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Native C++/Metal source snapshot at one revision for compiling print press surfaces."""

    revision: str
    folder: Path
    source: Path

    @cached_property
    def channel_listing(self) -> Outcome[bytes]:
        """Generated JSON listing of texel properties from `texel.h`."""
        return self.run_listing(Path("/dev/stdout"), self.folder / "graphics/materials/texel.h", self.folder / "graphics/shading")

    @cached_property
    def _kernels(self) -> Mapping[str, Path]:
        named_kernel = re.compile(r'(?:INSTANTIATE|host_name)\("(\w+)"|kernel[^\]]*\]\]\s*(?:void|auto)\s+(\w+)')
        return {hit[1] or hit[2]: file for file in sorted(self.folder.rglob("*.metal")) for hit in named_kernel.finditer(file.read_text())}

    def collect_sources(self, host: Path, /) -> Mapping[str, bytes]:
        """Collects headers, C++ units, referenced Metal kernels, and lowering scripts reached from `host`."""

        def reached(file: Path, /) -> Iterator[Path]:
            text, planned = file.read_text(encoding="utf-8"), file.suffix not in {".h", ".metal"}
            included = (folder / hit[1] for hit in re.finditer(r'^\s*#\s*(?:include|import)\s+["<]([^">]+)[">]', text, re.MULTILINE) for folder in (file.parent, self.folder, self.folder / _EMULATION))
            shaded = (self._kernels[hit[1]] for hit in re.finditer(r'"(\w+)"', text) if planned and hit[1] in self._kernels)
            behind = (file.with_name(f"{unit}.cpp") for unit in (file.stem, "darwin", "linux", "windows"))
            return map(Path.resolve, filter(Path.is_file, chain(included, shaded, behind)))

        tools = (file for file in (self.folder / _EMULATION).iterdir() if file.suffix in {".sh", ".awk", ".sed", ".rsp"})
        files = (file for file in chain(tools, reachable((host.resolve(),), reached)) if file.is_relative_to(self.folder))
        return {str(file.relative_to(self.folder)): file.read_bytes() for file in sorted(files)}

    def _run_tool(self, *command: str | Path) -> Outcome[bytes]:
        enter, place = ((), self.folder) if shutil.which("flakenv") is None else (("flakenv", "exec", "--dev-shell", "default", "--", "env", f"--chdir={self.folder}"), self.source)
        return run_command(*enter, *command, folder=place).map_error(lambda faults: Fault.of(Reason.INVALID, "design", faults[0].cause))

    def generate_limits(self, files: Iterable[str], /) -> Outcome[bytes]:
        """Generates the compiled C++ limits unit for all non-emulation headers in `files`."""
        unit, headers = self.folder / _LIMITS, (name for name in files if name.endswith(".h") and not Path(name).is_relative_to(_EMULATION))
        return self.run_listing(unit, ";".join(headers)).map(lambda _: unit.read_bytes())

    def run_listing(self, out: Path, *headers: Path | str) -> Outcome[bytes]:
        """Runs the native parameter listing script to emit JSON, preset headers, or limit checks."""
        return self._run_tool("bash", self.folder / "data/parameters/listing/listing.sh", out, ".", *headers)


# --- [EDITIONS]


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
        """Applies the dotted-path edits of variant `name` and returns a concrete single-sheet edition."""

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
        """Summarizes print stages and edition sheet count."""
        stages = " + ".join("/".join(str(stage[key]) for key in ("stage", "base") if key in stage) for stage in self.document.stages)
        count = len(self.document.variants)
        return f"design of {stages}{f' on {count} sheets' if count > 1 else ''}"

    def load(self, subject: str, /) -> Outcome[Mapping[str, Drawing]]:
        """Compiles one worker drawing per sheet variant in this edition."""
        pieces = {name: self.document.select_variant(name) for name in self.document.variants} or {"": Ok(self.document)}
        return combined(keyed(pieces.items()), self.press()).bind(
            lambda held, source: keyed((name, _compile_print(copy.replace(self, document=piece), source, subject)) for name, piece in held.items())
        )


class _PrintImage(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, tag="picture", tag_field="stage"):
    file: Name
    role: Name = "picture"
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


class _PrintSheet(msgspec.Struct, frozen=True, kw_only=True):
    look: Mapping[str, object]
    pictures: tuple[_PrintImage, ...]
    strokes: tuple[Mapping[str, object], ...]
    size: tuple[float, float]
    impression: int
    beneath: int
    back: int

    def c_initializer(self, at: int, planes: tuple[NDArray[numpy.float16], ...], /) -> str:
        size, place = self.pictures[0].placement(planes[0], self.size) if self.pictures else (self.size, (0.0, 0.0))
        pictures = ", ".join(f'{{imaging_print_role_{picture.role}, "{picture.role}{at}", {plane.shape[1]}, {plane.shape[0]}}}' for picture, plane in zip(self.pictures, planes, strict=True))
        strokes = ", ".join(f"imaging_warp_stroke_sheet{at}_stroke{index}" for index in range(len(self.strokes)))
        placed = f".size = {{{size[0]}F, {size[1]}F}}, .place = {{{place[0]}F, {place[1]}F}}, .impression = {self.impression}, .beneath = {self.beneath}, .back = {self.back}"
        return f"{{.proof = &{_PROOF}_sheet{at}, .pictures = {{{pictures}}}, .strokes = {{{strokes}}}, {placed}}}"


# --- [OPERATIONS] -----------------------------------------------------------------------


def open_press_source(scope: ExitStack, source: Path, revision: str = "", /) -> Outcome[PressSource]:
    """Stages a temporary snapshot of the C++/Metal include tree at `revision` (or working tree) for `scope`."""
    folder, git = Path(scope.enter_context(tempfile.TemporaryDirectory())).resolve(), partial(run_command, "git", folder=source)

    def extract_tar(content: bytes, /) -> None:
        with tarfile.open(fileobj=io.BytesIO(content)) as archive:
            archive.extractall(folder, filter="data")

    def copy_tree(_: bytes, /) -> Outcome[object]:
        return catch(shutil.copytree, exception=OSError)(source, folder, dirs_exist_ok=True).map_error(partial(Fault.of, Reason.UNREADABLE, source))

    described = git("describe", "--always", "--abbrev=12", "--exclude=*", revision or "--dirty").default_value(b"")
    held = git("archive", revision).map(extract_tar) if revision else copy_tree(described)
    return held.map(lambda _: PressSource(revision=described.decode().strip(), folder=folder, source=source))


def _compile_print(design: PrintDesign, source: PressSource, subject: str, /) -> Outcome[Drawing]:
    try:
        held = _parse_sheets(design.document.stages)
    except (ValueError, msgspec.ValidationError) as error:
        return Error(Fault.of(Reason.INVALID, subject, error))

    def emit_looks() -> Outcome[str]:
        with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
            header, out = Path(scratch, "design.h"), Path(scratch, "looks.h")
            header.write_bytes(b'#include "graphics/imaging/print/proof.h"\n#include "graphics/imaging/warping/strokes.h"\n')
            strokes = {f"sheet{at}_stroke{index}": stroke for at, sheet in enumerate(held) for index, stroke in enumerate(sheet.strokes)}
            header.with_suffix(".json").write_bytes(msgspec.json.encode({_PROOF: {f"sheet{at}": sheet.look for at, sheet in enumerate(held)}, "imaging_warp_stroke": strokes}))
            return source.run_listing(out, header).map(lambda _: re.sub(r"^#(?:pragma|include) .*\n", "", out.read_text(encoding="utf-8"), flags=re.MULTILINE))

    def load_image(picture: _PrintImage, /) -> Outcome[tuple[str, NDArray[numpy.float16]]]:
        return design.lookup.locate(picture.file).bind(lambda path: combined(file_hash(path), picture.read(path)).map(lambda digest, plane: (f"{picture.file} {digest.hex()[:12]}", plane)))

    def build_drawing(listing: bytes, stated: str, limits: bytes, read: tuple[tuple[tuple[str, NDArray[numpy.float16]], ...], ...], /) -> Drawing:
        library = {**reached, _LIMITS: limits}
        planes = tuple(tuple(plane for _, plane in pictures) for pictures in read)
        rows = ", ".join(sheet.c_initializer(at, own) for at, (sheet, own) in enumerate(zip(held, planes, strict=True)))
        files = {
            **library,
            **{f"{picture.role}{at}": plane.tobytes() for at, (sheet, own) in enumerate(zip(held, planes, strict=True)) for picture, plane in zip(sheet.pictures, own, strict=True)},
            **{host.name: host.read_bytes() for host in _HOSTS},
            "build.sh": Path(__file__).with_name("print.sh").read_bytes(),
            "job.h": f"{stated}const Print_sheet sheets[] = {{{rows}}};\n".encode(),
            "units.txt": "".join(f"{unit}\n" for unit in (*(host.name for host in _HOSTS), *library) if Path(unit).suffix in {".cpp", ".metal"}).encode(),
            "listing.json": listing,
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

    reached = {name: content for host in _HOSTS for name, content in source.collect_sources(host).items()}
    return combined(source.channel_listing, emit_looks(), source.generate_limits(reached), completed(completed(map(load_image, sheet.pictures)) for sheet in held)).map(build_drawing)


def _parse_sheets(stages: Sequence[Mapping[str, object]], before: tuple[_PrintSheet, ...] = (), face: tuple[float, float] | None = None, /) -> tuple[_PrintSheet, ...]:
    def parse_nested(key: str, held: tuple[_PrintSheet, ...], size: tuple[float, float] | None = None, /) -> tuple[_PrintSheet, ...]:
        return _parse_sheets(msgspec.convert(look[key], tuple[dict[str, object], ...]), held, size) if key in look else held

    match grouped((msgspec.convert(stage.get("stage"), str), stage) for stage in stages):
        case {"print": ({"stage": _, **look},), **inputs} if inputs.keys() <= {"picture", "stroke"}:
            pictures = msgspec.convert(inputs.get("picture", ()), tuple[_PrintImage, ...])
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
    under = parse_nested("on", before)
    behind = parse_nested("back", under, size)
    return (
        *behind,
        _PrintSheet(
            look={**{key: value for key, value in look.items() if key not in {"on", "back", "impression"}}, "sheet": sheet},
            pictures=pictures,
            strokes=strokes,
            size=size,
            impression=msgspec.convert(look.get("impression", 0), int),
            beneath=len(under) if "on" in look else 0,
            back=len(behind) if "back" in look else 0,
        ),
    )
