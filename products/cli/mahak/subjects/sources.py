"""Track where a subject came from and what a judge can see."""

from collections.abc import Callable, Iterator, Mapping
import copy
from difflib import get_close_matches
from enum import auto, StrEnum
from functools import cache
from itertools import chain
from pathlib import Path
from typing import Annotated, Protocol, Self, TYPE_CHECKING

from expression import Error, Ok
import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Factor, Frame, width_range_text
from rasm.rasters.files.clips import Clip
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Name, NonNegative, Positive
from rasm.records.files import nearest_folder
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

if TYPE_CHECKING:
    from rasm.mahak.rendering.drawings import Drawing

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ORIGINS]


class Route(StrEnum):
    """Only photographs and scans count as direct recordings."""

    PICTURE = auto()
    PHOTOGRAPH = auto()
    SCAN = auto()
    MAPS = auto()
    APPROXIMATED = auto()
    PROCEDURAL = auto()
    RENDER = auto()
    CPU = auto()
    GPU = auto()
    EXCHANGE = auto()

    @property
    def recorded(self) -> bool:
        """A recorded reference admits a discrimination test."""
        return self in {Route.PHOTOGRAPH, Route.SCAN}


class Provenance(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """An empty field withholds the claim about the source."""

    route: Route = Route.PICTURE
    producer: str = ""
    revision: str = ""
    specimen: str = ""
    input: str = ""
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}

    @classmethod
    def common(cls, *found: Self) -> Self:
        """Differing routes lose their recording claim. Only shared settings survive."""
        routes, shared = {origin.route for origin in found}, set.intersection(*(set(origin.settings.items()) for origin in found))
        texts = {name: dict.fromkeys(getattr(origin, name) for origin in found) for name in cls.__struct_fields__ if name not in {"route", "settings"}}
        return cls(route=next(iter(routes)) if len(routes) == 1 else Route.PICTURE, settings=dict(sorted(shared)), **{name: ", ".join(held) for name, held in texts.items() if all(held)})


# --- [EVIDENCE]


class _Source(Protocol):
    def describe(self, medium: Medium, /) -> str: ...
    def load(self, subject: str, /) -> "Outcome[Evidence | Mapping[str, Drawing]]": ...


class Evidence(msgspec.Struct, frozen=True, kw_only=True):
    """Frames stay in capture order. A clip can supply many from one file."""

    frames: tuple[tuple[Frame, Path], ...]
    identity: str
    provenance: Provenance
    said: tuple[tuple[str, str, object], ...] = ()
    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}

    @classmethod
    def merge(cls, parts: "tuple[Evidence, ...]", /) -> "Evidence":
        """Combines multiple specimen pieces under the first piece's provenance and merged diagnostics."""
        motion = grouped(item for part in parts for item in part.motion.items())
        return cls(
            frames=tuple(frame for part in parts for frame in part.frames),
            identity=parts[0].identity if len(parts) == 1 else content_hash(cls, *(part.identity for part in parts)).hex(),
            provenance=copy.replace(parts[0].provenance, input="\n".join(dict.fromkeys(part.provenance.input for part in parts))),
            faults=tuple(dict.fromkeys(fault for part in parts for fault in part.faults)),
            omitted=tuple(gap for part in parts for gap in part.omitted),
            motion={name: max(shares) for name, shares in motion.items()},
        )

    @property
    def rasters(self) -> Mapping[str, str]:
        """Frames cut from the same source share their original file."""
        return {frame.source: str(path) for frame, path in self.frames}

    def map_frames(self, transform: Callable[[Frame], Frame], /) -> Self:
        """Apply a change to each frame while retaining its source file and input order."""
        return msgspec.structs.replace(self, frames=tuple((transform(frame), path) for frame, path in self.frames))

    def load(self, _subject: str, /) -> "Outcome[Evidence]":
        """Captured frames need no drawing."""
        return Ok(self)

    def describe(self, medium: Medium, /) -> str:
        """Each clip counts once, regardless of its duration."""
        files, settings = grouped((path, frame) for frame, path in self.frames), self.provenance.settings
        (first, *rest), held = files, tuple(shown for shown, *_ in files.values())
        filmed = Clip.plays(first)
        kind = "clip" if filmed and self.provenance.route is Route.PICTURE else self.provenance.route
        scanned = f" ({settings['resolution']} if a scanner wrote it)" if "resolution" in settings else ""
        views = ", ".join(dict.fromkeys("/".join(frame.names) for frame in held if frame.names))
        grounds = (
            (sum(Factor.WIDTH in frame.unknown for frame in held if medium.uses_physical_scale), f"of unknown width{scanned}"),
            (sum(Factor.WIDTH in frame.estimated for frame in held), "with estimated width"),
        )
        more = f" and {len(rest)} more" if rest else ""
        parts = (
            f"clip of {len(files)} pictures from {first.name}" if held[0].is_clip and not filmed else f"{kind} {first.name}{more}",
            width_range_text(held),
            *(ground if count == len(held) else f"{count} {ground}" for count, ground in grounds if count),
            views and f"showing {views}",
            settings.get("exposures"),
        )
        return ", ".join(filter(None, parts))


# --- [SUBJECTS]


class Anchor(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The difference from the original is in just noticeable differences."""

    original: Name
    loss: Name
    amount: str = ""
    difference: NonNegative = 0.0
    attributes: Annotated[frozenset[Attribute], msgspec.Meta(min_length=1)]


class SubjectSpec(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Authored metadata shared by comparison entries, capture manifests, and resolved subjects."""

    name: str = ""
    medium: Medium | None = None
    reference: str = ""
    width: Positive | None = None
    thickness: Positive | None = None
    families: frozenset[str] = frozenset()
    anchor: Anchor | None = None
    missing: str = ""


class Subject(SubjectSpec, frozen=True, kw_only=True):
    """Relative references start in the subject's folder."""

    word: str
    source: _Source
    folder: Path = Path()


# --- [LOCATIONS]


class Place(msgspec.Struct, frozen=True, kw_only=True):
    """Resolved filesystem target with its non-hidden files, portable specifier, and trailing `#` qualifier."""

    path: Path
    word: str
    files: tuple[Path, ...] = ()
    said: str = ""

    @classmethod
    def from_path(cls, path: Path, said: str = "", /) -> Self:
        """A file names itself. A directory names its visible children in path order."""
        files = sorted(file for file in path.iterdir() if not file.name.startswith(".")) if path.is_dir() else (path,)
        return cls(path=path, word="#".join(filter(None, (portable_path(path), said))), files=tuple(files), said=said)


class Lookup(msgspec.Struct, frozen=True, kw_only=True):
    """A local path takes precedence over every library."""

    cache: Path
    folder: Path = Path()
    library: tuple[Path, ...] = ()
    medium: Medium | None = None
    width: float | None = None
    rate: float | None = None
    provenance: Provenance = Provenance()

    def locate(self, name: str, /) -> Outcome[Path]:
        """A library title must be unique across all search roots."""
        path = Path(name).expanduser()

        def candidates() -> Iterator[Iterator[Path]]:
            yield iter((self.folder / path,))
            yield (root / path for root in self.library)
            yield (folder.joinpath(*path.parts[1:]) for folder in _library_folders(self.library).get(path.parts[0], ()))

        match next(filter(None, (tuple(filter(Path.exists, held)) for held in candidates())), ()):
            case (only,):
                return Ok(only.resolve())
            case ():
                sought = (self.folder / path).resolve()
                near = nearest_folder(sought.parent)
                close = get_close_matches(sought.relative_to(near).parts[0], dict.fromkeys(chain((entry.name for entry in near.iterdir()), _library_folders(self.library))))
                return Error(Fault.of(Reason.ABSENT, near, f"Close: {', '.join(close)}" if close else None, member=name))
            case several:
                return Error(Fault.of(Reason.INVALID, name, f"It names {', '.join(map(str, several))}"))


# --- [OPERATIONS] -----------------------------------------------------------------------


def portable_path(path: Path, /) -> str:
    """Formats `path` relative to `~/` when under the user's home directory."""
    home = Path.home().resolve()
    return f"~/{path.relative_to(home)}" if path.is_relative_to(home) else str(path)


@cache
def _library_folders(library: tuple[Path, ...], /) -> Mapping[str, tuple[Path, ...]]:
    return grouped((folder.name, folder) for folder in dict.fromkeys(folder for root in library for folder in root.rglob("*/")))
