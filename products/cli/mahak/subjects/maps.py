"""Map sets of a surface, and the folders a reference library holds by title."""

from collections.abc import Iterable, Mapping
from functools import cache
from pathlib import Path

from expression import Error, Ok
import msgspec

from rasm.mahak.subjects.captures import Provenance, Route, Ruler
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive
from rasm.records.files import RecordFile
from rasm.records.mappings import grouped
from rasm.textures.materials.channels import map_kind, MapKind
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
        """Reads the maps of a folder with what the `source.json` beside them states, `width` standing for the meters across that it leaves out."""

        def surface(stated: _Stated, textures: TextureSet, /) -> "Maps":
            columns, rows = textures.extents[next(iter(textures.files))]
            across = stated.width_m or (width.width(columns) if isinstance(width, Ruler) else width)
            return cls(
                folder=folder,
                textures=textures if textures.size is not None or across is None else msgspec.structs.replace(textures, size=(across, across * rows / columns)),
                relief=stated.height_scale_m,
                provenance=stated.provenance or Provenance(route=Route.MAPS, input=str(folder)),
                reference=stated.reference,
            )

        stated = RecordFile(path=folder / "source.json", decoder=msgspec.json.Decoder(_Stated)).found().map(lambda found: found.default_value(_Stated()))
        return stated.bind(lambda held: combined(Ok(held), TextureSet.read(files, size=held.size_m)).map(surface))

    @staticmethod
    def recognized(files: Iterable[Path], /) -> bool:
        """Whether the names of some pictures tell the maps of one surface: its relief, or a color beside another map."""
        roles = {kind for file in files for kind in map_kind(file).to_list()}
        return not roles.isdisjoint({MapKind.DISPLACEMENT, MapKind.NORMAL, MapKind.NORMAL_DX, MapKind.BUMP}) or (MapKind.BASE_COLOR in roles and len(roles) > 1)

    @property
    def files(self) -> tuple[Path, ...]:
        """Every map once, a packed one included."""
        return tuple(dict.fromkeys(self.textures.files.values()))

    @property
    def channels(self) -> Mapping[MapKind, Path]:
        """Each map by the role its name gives it."""
        return self.textures.files

    @property
    def size(self) -> tuple[float, float] | None:
        """Meters it spans across and down."""
        return self.textures.size

    @property
    def width(self) -> float | None:
        """Meters its columns span."""
        return None if self.size is None else self.size[0]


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
