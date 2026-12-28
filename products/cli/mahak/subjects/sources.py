"""Subject provenance, evidence records, source protocol, and path lookup."""

from collections.abc import Iterator, Mapping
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


class Route(StrEnum):
    """Production route of a source; unstated routes count as synthetic."""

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
        """Whether this route is a direct optical recording (photograph or scan)."""
        return self in {Route.PHOTOGRAPH, Route.SCAN}


class Provenance(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Recorded origin and rendering metadata of a source."""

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
        """Intersection of routes, settings, and populated fields across multiple provenances."""
        routes, shared = {origin.route for origin in found}, set.intersection(*(set(origin.settings.items()) for origin in found))
        texts = {name: dict.fromkeys(getattr(origin, name) for origin in found) for name in cls.__struct_fields__ if name not in {"route", "settings"}}
        return cls(route=routes.pop() if len(routes) == 1 else Route.PICTURE, settings=dict(sorted(shared)), **{name: ", ".join(held) for name, held in texts.items() if all(held)})


class Anchor(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Calibration anchor naming an original, applied degradation, JND difference, and affected attributes."""

    original: Name
    loss: Name
    amount: str = ""
    difference: NonNegative = 0.0
    attributes: Annotated[frozenset[Attribute], msgspec.Meta(min_length=1)]


class Source(Protocol):
    """Contract for any resolved subject source (captured evidence, material design, print, or map set)."""

    def describe(self, medium: Medium, /) -> str:
        """Human-readable summary of what was read."""

    def load(self, subject: str, /) -> "Outcome[Evidence | Mapping[str, Drawing]]":
        """Returns captured evidence directly, or drawable surfaces keyed by specimen name."""


class Evidence(msgspec.Struct, frozen=True, kw_only=True):
    """Captured or rendered frames with backing paths, content identity, provenance, and diagnostics."""

    frames: tuple[tuple[Frame, Path], ...]
    identity: str
    provenance: Provenance
    said: tuple[tuple[str, str, object], ...] = ()
    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}

    @property
    def rasters(self) -> Mapping[str, str]:
        """Mapping from frame source ID to local file path."""
        return {frame.source: str(path) for frame, path in self.frames}

    def load(self, _subject: str, /) -> "Outcome[Evidence]":
        """Returns this evidence unchanged."""
        return Ok(self)

    def describe(self, medium: Medium, /) -> str:
        """Summary of files, physical width certainty, and views represented."""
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
        parts = (
            f"clip of {len(files)} pictures from {first.name}" if held[0].is_clip and not filmed else f"{kind} {first.name}{f' and {len(rest)} more' if rest else ''}",
            width_range_text(held),
            *(ground if count == len(held) else f"{count} {ground}" for count, ground in grounds if count),
            views and f"showing {views}",
            settings.get("exposures"),
        )
        return ", ".join(filter(None, parts))

    @classmethod
    def merge(cls, parts: "tuple[Evidence, ...]", /) -> "Evidence":
        """Combines multiple specimen pieces under the first piece's provenance and merged diagnostics."""
        motion = grouped(chain.from_iterable(part.motion.items() for part in parts))
        return cls(
            frames=tuple(chain.from_iterable(part.frames for part in parts)),
            identity=parts[0].identity if len(parts) == 1 else content_hash(cls, *(part.identity for part in parts)).hex(),
            provenance=copy.replace(parts[0].provenance, input="\n".join(dict.fromkeys(part.provenance.input for part in parts))),
            faults=tuple(dict.fromkeys(chain.from_iterable(part.faults for part in parts))),
            omitted=tuple(chain.from_iterable(part.omitted for part in parts)),
            motion={name: max(shares) for name, shares in motion.items()},
        )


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
    """Resolved subject with its portable specifier, source implementation, and base folder."""

    word: str
    source: Source
    folder: Path = Path()


class Place(msgspec.Struct, frozen=True, kw_only=True):
    """Resolved filesystem target with its non-hidden files, portable specifier, and trailing `#` qualifier."""

    path: Path
    word: str
    files: tuple[Path, ...] = ()
    said: str = ""

    @classmethod
    def from_path(cls, path: Path, said: str = "", /) -> Self:
        """Inspects `path`, listing non-hidden direct children when it is a directory."""
        files = sorted(file for file in path.iterdir() if not file.name.startswith(".")) if path.is_dir() else (path,)
        return cls(path=path, word="#".join(filter(None, (portable_path(path), said))), files=tuple(files), said=said)


class Lookup(msgspec.Struct, frozen=True, kw_only=True):
    """Search context for locating paths, library titles, and default capture overrides."""

    cache: Path
    folder: Path = Path()
    library: tuple[Path, ...] = ()
    medium: Medium | None = None
    width: float | None = None
    rate: float | None = None
    provenance: Provenance = Provenance()

    def locate(self, name: str, /) -> Outcome[Path]:
        """Locates `name` relative to `folder`, under `library` roots, or by library folder title."""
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


@cache
def _library_folders(library: tuple[Path, ...], /) -> Mapping[str, tuple[Path, ...]]:
    return grouped((folder.name, folder) for folder in dict.fromkeys(folder for root in library for folder in root.rglob("*/")))


def portable_path(path: Path, /) -> str:
    """Formats `path` relative to `~/` when under the user's home directory."""
    home = Path.home().resolve()
    return f"~/{path.relative_to(home)}" if path.is_relative_to(home) else str(path)
