"""Surfaces a subject states: the design that forms one or the maps that hold it, with the folders a reference library holds by title."""

from collections.abc import Iterable, Mapping, Sequence
import copy
from functools import cache, reduce
import math
from pathlib import Path
import re

from expression import Error, Ok
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Provenance, Route, Ruler
from rasm.records.faults import combined, Fault, keyed, Outcome, Reason
from rasm.records.fields import NonNegative, Positive
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped
from rasm.records.names import words
from rasm.textures.materials.texture_sets import MapKind, TextureSet

# --- [TYPES] ----------------------------------------------------------------------------

# --- [DESIGNS]


class Variant(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A named state of a design: new values by their places in its document, `formed.0.file`, a stage by its number or its `name`."""

    edits: Mapping[str, object] = {}
    approved: bool = False


class Document(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A design as the material library states one: stages that form the thing, stages that wear it, the fields and chains they share, its variants and where its numbers come from."""

    formed: tuple[Mapping[str, object], ...] = ()
    weathered: tuple[Mapping[str, object], ...] = ()
    fields: Mapping[str, Mapping[str, object]] = {}
    chains: Mapping[str, object] = {}
    variants: Mapping[str, Variant] = {}
    source: str = ""

    @property
    def stages(self) -> tuple[Mapping[str, object], ...]:
        """Every stage in the order it forms the thing."""
        return self.formed + self.weathered

    @property
    def printed(self) -> bool:
        """Whether a press forms it, from plates, ink and paper."""
        return any(stage.get("stage") == "print" for stage in self.stages)

    @classmethod
    def chain(cls, word: str, /) -> "Document | None":
        """Reads materials written one after another, `satin_copper+material_scratches/ticks`: a finished one by its name, or a stage with a preset. Every stage opens with `material_`, and no finished material does."""
        parts = tuple(re.fullmatch(r"(\w+)(?:/([\w-]+))?", part.strip()) for part in word.split("+"))
        formed = tuple({"stage": part[1], "base": part[2]} if part[2] else {"stage" if part[1].startswith("material_") else "chain": part[1]} for part in parts if part is not None)
        return cls(formed=formed) if len(formed) == len(parts) else None


class Design(msgspec.Struct, frozen=True, kw_only=True):
    """A design with the folders its pictures are named from, its own and those of a reference library, which stay out of the document."""

    document: Document
    folder: Path = Path()
    library: tuple[Path, ...] = ()

    @property
    def medium(self) -> Medium:
        """What it is graded as where nobody states it."""
        return Medium.PRINT if self.document.printed else Medium.MATERIAL

    @property
    def description(self) -> str:
        """The stages and finished materials it lays over each other."""
        stages = " + ".join("/".join(str(stage[key]) for key in ("stage", "base", "chain") if key in stage) for stage in self.document.stages)
        return f"design of {stages}{f' on {len(self.document.variants)} sheets' if self.document.printed and self.document.variants else ''}"

    @property
    def pieces(self) -> "Outcome[Mapping[str, Design]]":
        """The things it makes, each by the name of its specimen: a print a sheet for each of its variants, as prints differ from sheet to sheet, and any other design one.

        Returns:
            The designs, or the fault of an edit whose place the document lacks.
        """
        if not (self.document.printed and self.document.variants):
            return Ok({"": self})
        plain = msgspec.to_builtins(copy.replace(self.document, variants={}))

        def edited(name: str, variant: Variant, /) -> Outcome[Design]:
            try:
                changed = reduce(lambda held, edit: _placed(held, re.findall(r"[^.\[\]]+", edit[0]), edit[1]), variant.edits.items(), plain)
                return Ok(copy.replace(self, document=msgspec.convert(changed, Document)))
            except (LookupError, ValueError) as error:
                return Error(Fault.of(Reason.INVALID, f"variant {name}", error))

        return keyed((name, edited(name, variant)) for name, variant in self.document.variants.items())

    def picture(self, name: str, /) -> Outcome[Path]:
        """Finds a picture by its path from the folder of the design, or by the title of its folder in the library, `title/picture.tif`."""
        path = Path(name)
        own = self.folder / path.expanduser()
        match own.is_file(), path.parent.parts:
            case True, _:
                return Ok(own)
            case False, ():
                return Error(Fault.of(Reason.ABSENT, self.folder, member=name))
            case _:
                return titled(self.library, str(path.parent)).map(lambda folder: folder / path.name)


# --- [MAPS]


class _Stated(msgspec.Struct, frozen=True):
    size_m: tuple[Positive, Positive] | None = None
    width_m: Positive | None = None
    height_scale_m: NonNegative | None = None
    provenance: Provenance | None = None
    reference: str = ""


class Maps(msgspec.Struct, frozen=True, kw_only=True):
    """A surface a folder of maps holds, with its relief in meters where stated and the word of what it stands beside."""

    folder: Path
    textures: TextureSet
    relief: float | None = None
    provenance: Provenance
    reference: str = ""

    @classmethod
    def of(cls, folder: Path, files: Iterable[Path], width: float | Ruler | None = None, /) -> "Outcome[Maps]":
        """Reads the maps of a folder with what its supplier states in the `source.json` beside them.

        A `width` its caller states wins over the supplier's, carries the relief with it and leaves both numbers in the settings.

        Returns:
            The set, or the faults of an unreadable map or statement.
        """

        def surface(stated: _Stated, textures: TextureSet, /) -> "Maps":
            columns, rows = textures.extents[next(iter(textures.files))]
            wide, high = stated.size_m or (stated.width_m, None)
            across = (width.width(columns) if isinstance(width, Ruler) else width) or wide
            share = 1.0 if across is None or wide is None else across / wide
            held = stated.provenance or Provenance(route=Route.MAPS, input=f"{folder.parent.name}/{folder.name}")
            origin = copy.replace(held, route=Route.MAPS) if held.route.recorded else held
            differs = {} if math.isclose(share, 1.0, rel_tol=0.01) else {"width": f"{across:g} m stated, {wide:g} m by its supplier"}
            return cls(
                folder=folder,
                textures=copy.replace(textures, size=None if across is None else (across, across * rows / columns if high is None else high * share)),
                relief=None if stated.height_scale_m is None else stated.height_scale_m * share,
                provenance=copy.replace(origin, settings={**origin.settings, **differs}),
                reference=stated.reference,
            )

        stated = RecordFile(path=folder / "source.json", decoder=msgspec.json.Decoder(_Stated)).found().map(lambda found: found.default_value(_Stated()))
        return stated.bind(lambda held: combined(Ok(held), TextureSet.read(files)).map(surface))

    @staticmethod
    def recognized(files: Iterable[Path], /) -> bool:
        """Whether the names of some pictures tell the maps of one surface: its relief, or a color beside another map.

        Returns:
            True for a map set. A last letter counts only beside both a color and a normal, as `wall-n.jpg` can be its north side and `wall-d.jpg` the fourth picture of it.
        """

        def lettered(file: Path, /) -> bool:
            return MapKind.of(file) is not None and MapKind.of(Path("_".join(word for word in words(file.stem) if len(word) > 1))) is None

        told = {file: kind for file, kind in MapKind.of_files(files).items() if kind is not None}
        roles = frozenset(told.values())
        held = roles if {MapKind.BASE_COLOR, MapKind.NORMAL} <= roles else frozenset(kind for file, kind in told.items() if not lettered(file))
        return not held.isdisjoint({MapKind.DISPLACEMENT, MapKind.NORMAL, MapKind.NORMAL_DX, MapKind.BUMP}) or (MapKind.BASE_COLOR in held and len(held) > 1)

    @property
    def files(self) -> tuple[Path, ...]:
        """Every map once, a packed one included."""
        return tuple(dict.fromkeys(self.textures.files.values()))

    @property
    def description(self) -> str:
        """The maps it holds, the meters they span and the files no map was read from."""
        extent = self.provenance.settings.get("width") or ("of unknown width" if self.textures.size is None else f"{self.textures.size[0]:g} m across")
        unread = f"without {', '.join(file.name for file in self.textures.unmatched)}, which names no map" if self.textures.unmatched else ""
        return ", ".join(filter(None, (f"maps of {', '.join(kind.name.casefold().replace('_', ' ') for kind in self.textures.files)}", extent, unread)))

    def lacking(self, _: Medium | None, /) -> tuple[str, ...]:
        """What it leaves unsaid of itself, apart from the renderer that will draw it."""
        return (*(("width",) if self.textures.size is None else ()), *copy.replace(self.provenance, renderer=Route.CPU, output_transform=Route.CPU).lacking)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DESIGNS]


def _placed(held: object, steps: Sequence[str], value: object, /) -> object:
    """Puts a value at a place of nested mappings and lists, a list reached by a number or by the `name` of one of its rows.

    Returns:
        What was held with the value in its place.

    Raises:
        ValueError: A step is neither a name nor a number of a list, or goes into a plain value.
    """
    match held, steps:
        case _, []:
            return value
        case {**members}, [step, *rest]:
            return {**members, step: _placed(members.get(step, {}), rest, value)}
        case [*rows], [step, *rest]:
            at = next((nth for nth, row in enumerate(rows) if isinstance(row, Mapping) and row.get("name") == step), None)
            nth = int(step) if at is None else at
            return [*rows[:nth], _placed(rows[nth], rest, value), *rows[nth + 1 :]]
        case _:
            raise ValueError(f"{'.'.join(steps)} goes into a value that holds nothing")


# --- [LIBRARY]


@cache
def shelved(library: tuple[Path, ...], /) -> Mapping[str, tuple[Path, ...]]:
    """Folders of a reference library by title, up to three levels below its roots."""
    return grouped((folder.name, folder) for folder in dict.fromkeys(folder for root in library for level in ("*/", "*/*/", "*/*/*/") for folder in root.glob(level)))


def titled(library: tuple[Path, ...], title: str, /) -> Outcome[Path]:
    """Finds the one folder of a reference library with a title, or at a path below one of its roots."""
    match tuple(folder for root in library if (folder := root / title).is_dir()) or shelved(library).get(title, ()):
        case (folder,):
            return Ok(folder)
        case ():
            return Error(Fault.of(Reason.ABSENT, library or "reference library", member=title))
        case several:
            return Error(Fault.of(Reason.INVALID, title, several))
