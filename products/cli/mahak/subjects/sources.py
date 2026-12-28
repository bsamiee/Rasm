"""What a word can name: a thing by its origin and what shows it, and the lookup that leads from a word to a place."""

from collections.abc import Callable, Iterator, Mapping
import copy
from difflib import get_close_matches
from functools import cache
from itertools import chain
from pathlib import Path
from typing import Annotated, Protocol, Self, TYPE_CHECKING

from expression import Error, Ok
import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Factor, Frame, spanned
from rasm.rasters.files.clips import Clip
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Name, NonNegative
from rasm.records.files import nearest_folder
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

if TYPE_CHECKING:
    from rasm.mahak.rendering.drawings import Drawing
    from rasm.mahak.subjects.designs import Design

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ORIGINS]


class Route(FieldEnum):
    """How a thing reached its pictures, each way open to different losses, with what of its origin the ledger needs stated. Its file is all the revision a render or a downloaded map set has, and Mahak itself renders maps and what a processor forms."""

    PICTURE = "picture", ()
    PHOTOGRAPH = "photograph", ("producer", "output_transform")
    SCAN = "scan", ("producer", "output_transform")
    MAPS = "maps", ("producer",)
    RENDER = "render", ("renderer", "output_transform")
    CPU = "cpu", ("producer", "revision")
    GPU = "gpu", ("producer", "revision", "renderer", "output_transform")
    EXCHANGE = "exchange", ("producer", "revision", "renderer", "output_transform")

    needs: tuple[str, ...]

    @property
    def recorded(self) -> bool:
        """Whether an instrument recorded a real thing."""
        return self in {Route.PHOTOGRAPH, Route.SCAN}


class Provenance(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The origin of a source, with what identifies its producer, its specimen and its renderer."""

    route: Route = Route.PICTURE
    producer: str = ""
    revision: str = ""
    specimen: str = ""
    input: str = ""
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}

    @property
    def lacking(self) -> tuple[str, ...]:
        """What the ledger still needs to identify the source, before all else what it is."""
        unsaid = " and ".join(f"`{name}`" for name in self.route.needs if not getattr(self, name).strip())
        texts = (self.route is Route.PICTURE, "origin, as `#photograph`, `#scan` or `#render` behind its name says it"), (unsaid, f"{unsaid}, as the `provenance` of a captures.json does")
        return tuple(text for lacks, text in texts if lacks)

    @classmethod
    def agreed(cls, *found: Self) -> Self:
        """What some pictures say of their origin together: the route and the settings all of them share, and each name where all have one."""
        routes, first = {origin.route for origin in found}, found[0]
        texts = {name: dict.fromkeys(getattr(origin, name) for origin in found) for name in cls.__struct_fields__ if name not in {"route", "settings"}}
        return cls(
            route=first.route if len(routes) == 1 else Route.PICTURE,
            settings={name: text for name, text in first.settings.items() if all(origin.settings.get(name) == text for origin in found)},
            **{name: ", ".join(held) for name, held in texts.items() if all(held)},
        )


class Anchor(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A real original, untouched or with one thing taken away by a measured amount, which shows whether a judge sees the loss.

    `original` names the picture every step was made from, `loss` what was taken away, `amount` how much in its own
    unit, `difference` how far the step stands from the original in just noticeable differences, and `attributes` what the loss lowers.
    """

    original: Name
    loss: Name
    amount: str = ""
    difference: NonNegative = 0.0
    attributes: Annotated[frozenset[Attribute], msgspec.Meta(min_length=1)]


# --- [SOURCES]


class Source(Protocol):
    """One kind of thing a word can name. A module with such a class, and a function that recognizes it in a place, adds a kind once the catalog lists that function."""

    def described(self, medium: Medium | None, /) -> str:
        """Says in a few words what was read, graded as a medium."""

    def shown(self, subject: str, form: "Outcome[Callable[[Design, str], Outcome[Drawing]]]", /) -> "Outcome[Evidence | Mapping[str, Drawing]]":
        """Gives the pictures it holds, or a surface to draw for each piece of the thing by the name of its specimen, a design formed by the native library where there is one."""


class Evidence(msgspec.Struct, frozen=True, kw_only=True):
    """The pictures of one source with the file of each, whether a camera or a worker made them, and what reading or drawing them found."""

    frames: tuple[tuple[Frame, Path], ...]
    identity: str
    provenance: Provenance
    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}

    @property
    def rasters(self) -> Mapping[str, str]:
        """The file behind each source."""
        return {frame.source: str(path) for frame, path in self.frames}

    def shown(self, _subject: str, _form: object, /) -> "Outcome[Evidence]":
        """Gives the pictures as they are."""
        return Ok(self)

    def described(self, medium: Medium | None, /) -> str:
        """The files, the meters they span with how far a width nobody states can be trusted, and the views they show."""
        files, settings = grouped((path, frame) for frame, path in self.frames), self.provenance.settings
        (first, *rest), held = files, tuple(shown for shown, *_ in files.values())
        filmed = first.suffix.lower() in Clip.suffixes
        kind = "clip" if filmed and self.provenance.route is Route.PICTURE else self.provenance.route
        unknown = " ".join(("of unknown width", *(f"({settings[name]} if a scanner wrote it)" for name in ("resolution",) if name in settings)))
        unscaled = sum(Factor.WIDTH in frame.unknown for frame in held if medium is None or medium.scaled)
        grounds = (unknown, unscaled), ("estimated from the focus distance", sum(Factor.WIDTH in frame.estimated for frame in held))
        parts = (
            f"clip of {len(files)} pictures from {first.name}" if held[0].moving and not filmed else f"{kind} {first.name}{f' and {len(rest)} more' if rest else ''}",
            spanned(held),
            *(ground if count == len(held) else f"{count} {ground}" for ground, count in grounds if count),
            *(f"showing {', '.join(views)}" for views in (dict.fromkeys("/".join(frame.names) for frame in held if frame.view is not None),) if views),
            settings.get("exposures"),
        )
        return ", ".join(filter(None, parts))

    @classmethod
    def joined(cls, parts: "tuple[Evidence, ...]", /) -> "Evidence":
        """Brings together what was acquired of several pieces, under the origin of the first and the inputs of all."""
        motion = grouped(chain.from_iterable(part.motion.items() for part in parts))
        return cls(
            frames=tuple(chain.from_iterable(part.frames for part in parts)),
            identity=parts[0].identity if len(parts) == 1 else content_hash(cls, *(part.identity for part in parts)).hex(),
            provenance=copy.replace(parts[0].provenance, input="\n".join(dict.fromkeys(part.provenance.input for part in parts))),
            faults=tuple(dict.fromkeys(chain.from_iterable(part.faults for part in parts))),
            omitted=tuple(chain.from_iterable(part.omitted for part in parts)),
            motion={name: max(shares) for name, shares in motion.items()},
        )


# --- [SUBJECTS]


class Subject(msgspec.Struct, frozen=True, kw_only=True):
    """One thing to compare, with the names a judge may give it and what it stands beside.

    `word` names it again on the command line, from any folder and from the home of any machine. `medium` is None where neither it nor the caller states one.
    `reference` is the word of what it stands beside, its path starting at `folder`, and `width` the meters its row
    states for both. `families` are the names that count as recognizing it and `missing` what it cannot show yet.
    """

    name: str
    word: str
    source: Source
    medium: Medium | None = None
    reference: str = ""
    folder: Path = Path()
    width: float | None = None
    thickness: float | None = None
    families: frozenset[str] = frozenset()
    anchor: Anchor | None = None
    missing: str = ""


class Place(msgspec.Struct, frozen=True, kw_only=True):
    """Where a word leads: a file, or a folder with the `files` in it, and what a person says behind the `#`. `word` leads there again from any folder."""

    path: Path
    word: str
    files: tuple[Path, ...] = ()
    said: str = ""

    @classmethod
    def of(cls, path: Path, said: str = "", /) -> Self:
        """Looks into a path, past the files a system hides."""
        files = sorted(file for file in path.iterdir() if not file.name.startswith(".")) if path.is_dir() else (path,)
        return cls(path=path, word="#".join(filter(None, (spelled(path), said))), files=tuple(files), said=said)

    @property
    def name(self) -> str:
        """What it is called with the folder that holds it."""
        return f"{self.path.parent.name}/{self.path.name}"

    @property
    def folder(self) -> Path:
        """The folder it is, or the one its file lies in."""
        return self.path if self.path.is_dir() else self.path.parent

    def subject(self, source: Source, /, *, medium: Medium | None, reference: str = "", thickness: float | None = None) -> Subject:
        """The thing found there, as its source alone tells it."""
        return Subject(name=self.name, word=self.word, source=source, medium=medium, reference=reference, folder=self.folder, thickness=thickness)


class Lookup(msgspec.Struct, frozen=True, kw_only=True):
    """Where words are looked up, with what a caller states of pictures and map sets that say nothing themselves.

    `cache` keeps camera raw and HEIC photographs developed. `folder` is where relative paths start, `library` the
    folders holding references by title, and `presets` tells whether a material library can read materials joined by
    `+` as a design. `width` is the meters a thing spans, which wins over its supplier, a scanner and a camera.
    Numbered pictures of a folder are the frames of a clip where a `rate` plays them or their medium has clips alone,
    and stills otherwise.
    """

    cache: Path
    folder: Path = Path()
    library: tuple[Path, ...] = ()
    presets: bool = False
    medium: Medium | None = None
    width: float | None = None
    rate: float | None = None

    def found(self, name: str, /) -> Outcome[Path]:
        """Finds a file or folder by its path from the folder or below a root of the library, or by the title of its folder there, `title/picture.tif`.

        Returns:
            Its path, or a fault with the names close to one that leads nowhere.
        """
        path = Path(name).expanduser()

        def places() -> Iterator[Iterator[Path]]:
            yield iter((self.folder / path,))
            yield (root / path for root in self.library)
            yield (folder.joinpath(*path.parts[1:]) for folder in _titles(self.library).get(path.parts[0], ()))

        match next(filter(None, (tuple(filter(Path.exists, held)) for held in places())), ()):
            case (only,):
                return Ok(only.resolve())
            case ():
                sought = (self.folder / path).resolve()
                near = nearest_folder(sought.parent)
                close = get_close_matches(sought.relative_to(near).parts[0], dict.fromkeys(chain((entry.name for entry in near.iterdir()), _titles(self.library))))
                return Error(Fault.of(Reason.ABSENT, near, f"Close: {', '.join(close)}" if close else None, member=name))
            case several:
                return Error(Fault.of(Reason.INVALID, name, several))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _titles(library: tuple[Path, ...], /) -> Mapping[str, tuple[Path, ...]]:
    """Folders of a reference library by title, up to three levels below its roots."""
    return grouped((folder.name, folder) for folder in dict.fromkeys(folder for root in library for level in ("*/", "*/*/", "*/*/*/") for folder in root.glob(level)))


def spelled(path: Path, /) -> str:
    """Spells a path from the home folder where it lies below it, so another machine finds it too."""
    home = Path.home().resolve()
    return f"~/{path.relative_to(home)}" if path.is_relative_to(home) else str(path)
