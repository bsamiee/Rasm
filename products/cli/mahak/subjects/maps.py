"""Map sets of a surface, and the folders a reference library holds by title."""

from collections.abc import Iterable, Mapping
from functools import cache
import math
from pathlib import Path

from expression import Error, Ok
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Provenance, Route, Ruler
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped
from rasm.records.names import words
from rasm.textures.materials.channels import MapKind
from rasm.textures.materials.texture_sets import TextureSet

# --- [TYPES] ----------------------------------------------------------------------------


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
            origin = msgspec.structs.replace(held, route=Route.MAPS) if held.route.recorded else held
            differs = {} if math.isclose(share, 1.0, rel_tol=0.01) else {"width": f"{across:g} m stated, {wide:g} m by its supplier"}
            return cls(
                folder=folder,
                textures=msgspec.structs.replace(textures, size=None if across is None else (across, across * rows / columns if high is None else high * share)),
                relief=None if stated.height_scale_m is None else stated.height_scale_m * share,
                provenance=msgspec.structs.replace(origin, settings={**origin.settings, **differs}),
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
    def size(self) -> tuple[float, float] | None:
        """Meters it spans across and down."""
        return self.textures.size

    @property
    def description(self) -> str:
        """The maps it holds, the meters they span and the files no map was read from."""
        extent = self.provenance.settings.get("width") or ("of unknown width" if self.size is None else f"{self.size[0]:g} m across")
        unread = f"without {', '.join(file.name for file in self.textures.unmatched)}, which names no map" if self.textures.unmatched else ""
        return ", ".join(filter(None, (f"maps of {', '.join(kind.name.casefold().replace('_', ' ') for kind in self.textures.files)}", extent, unread)))

    def lacking(self, _: Medium | None, /) -> tuple[str, ...]:
        """What it leaves unsaid of itself, apart from the renderer that will draw it."""
        return (*(("width",) if self.size is None else ()), *msgspec.structs.replace(self.provenance, renderer=Route.CPU, output_transform=Route.CPU).lacking)


# --- [OPERATIONS] -----------------------------------------------------------------------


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
