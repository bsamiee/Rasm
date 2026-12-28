"""Map sets of a surface, and the sets a reference library holds by title."""

from collections.abc import Mapping
from functools import cache, cached_property
from pathlib import Path

from expression import Error, Ok
import msgspec

from rasm.mahak.subjects.captures import Provenance, Route, STILLS
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive
from rasm.records.files import RecordFile
from rasm.records.names import words
from rasm.records.traversal import grouped
from rasm.textures.materials.channels import map_kind, MapKind

# --- [TYPES] ----------------------------------------------------------------------------


class _Stated(msgspec.Struct, frozen=True):
    size_m: tuple[Positive, Positive] | None = None
    width_m: Positive | None = None
    height_scale_m: NonNegative | None = None
    provenance: Provenance | None = None
    reference: str | None = None


class Maps(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """A surface a folder of maps holds, with the meters it spans and its relief in meters where stated."""

    folder: Path
    width: float | None = None
    size: tuple[float, float] | None = None
    relief: float | None = None
    provenance: Provenance | None = None
    reference: Path | None = None

    @classmethod
    def of(cls, folder: Path, width: float | None = None, /) -> "Outcome[Maps]":
        """Reads a folder with what the `source.json` beside its maps states, `width` standing for one it leaves out."""

        def spanned(held: _Stated, /) -> "Maps":
            return cls(
                folder=folder.resolve(),
                width=min(held.size_m) if held.size_m else held.width_m or width,
                size=held.size_m,
                relief=held.height_scale_m,
                provenance=held.provenance,
                reference=(folder / held.reference).resolve() if held.reference else None,
            )

        return RecordFile(path=folder / "source.json", decoder=msgspec.json.Decoder(_Stated)).found().map(lambda found: spanned(found.default_value(_Stated())))

    @property
    def origin(self) -> Provenance:
        """Where the set comes from, its folder standing for an origin nobody states."""
        return self.provenance or Provenance(route=Route.MAPS, input=str(self.folder))

    @cached_property
    def files(self) -> tuple[Path, ...]:
        """Maps of the folder, without the picture that previews them."""
        return tuple(sorted(file for file in self.folder.iterdir() if file.suffix.lower() in STILLS and "preview" not in words(file.stem.casefold())))

    @cached_property
    def channels(self) -> Mapping[MapKind, Path]:
        """Each map by the role its name gives it."""
        return {kind: file for file in self.files for kind in map_kind(file).to_list()}

    @property
    def surface(self) -> bool:
        """Whether the files describe one surface, by its relief or by a color beside another map."""
        roles = self.channels.keys()
        return not roles.isdisjoint({MapKind.DISPLACEMENT, MapKind.NORMAL, MapKind.NORMAL_DX, MapKind.BUMP}) or (MapKind.BASE_COLOR in roles and len(roles) > 1)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _shelved(library: tuple[Path, ...], /) -> Mapping[str, tuple[Path, ...]]:
    return grouped((folder.name, folder) for folder in dict.fromkeys(folder for root in library for level in ("*/", "*/*/", "*/*/*/") for folder in root.glob(level)))


def titled(library: tuple[Path, ...], title: str, /) -> Outcome[Path]:
    """Finds the one folder of a reference library with a title, up to three levels below its roots, or at a path below one."""
    match tuple(folder for root in library if (folder := root / title).is_dir()) or _shelved(library).get(title, ()):
        case (folder,):
            return Ok(folder)
        case ():
            return Error(Fault.of(Reason.ABSENT, library or "reference library", member=title))
        case several:
            return Error(Fault.of(Reason.INVALID, title, several))
