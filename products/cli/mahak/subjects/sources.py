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
from rasm.mahak.views.shots import Channel
from rasm.rasters.files.clips import Clip
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Name, NonNegative, Positive
from rasm.records.files import nearest_folder
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

if TYPE_CHECKING:
    from rasm.mahak.rendering.drawings import Drawing
    from rasm.mahak.subjects.designs import Design

# --- [TYPES] ----------------------------------------------------------------------------


class Route(FieldEnum):
    """How a thing reached its pictures: whether an instrument recorded a real one, what of a real one it settles as a reference, and what the ledger needs stated.

    `picture` is anything nobody tells more of. `maps` were measured on a real surface, `approximated` ones guessed from a
    photograph and `procedural` ones computed. A thing somebody made shows whether ours is wanted over it, and never how the
    real one looks. Mahak renders maps and what a processor forms.
    """

    PICTURE = "picture", False, tuple(Attribute), ()
    PHOTOGRAPH = "photograph", True, tuple(Attribute), ("producer", "output_transform")
    SCAN = "scan", True, tuple(Attribute), ("producer", "output_transform")
    MAPS = "maps", False, tuple(Attribute), ("producer",)
    APPROXIMATED = "approximated", False, (*Channel.COLOR.attributes, Attribute.BEAUTY), ("producer",)
    PROCEDURAL = "procedural", False, (Attribute.BEAUTY,), ("producer",)
    RENDER = "render", False, (Attribute.BEAUTY,), ("renderer", "output_transform")
    CPU = "cpu", False, (Attribute.BEAUTY,), ("producer", "revision")
    GPU = "gpu", False, (Attribute.BEAUTY,), ("producer", "revision", "renderer", "output_transform")
    EXCHANGE = "exchange", False, (Attribute.BEAUTY,), ("producer", "revision", "renderer", "output_transform")

    recorded: bool
    settles: tuple[Attribute, ...]
    needs: tuple[str, ...]


class Provenance(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The origin of a source."""

    route: Route = Route.PICTURE
    producer: str = ""
    revision: str = ""
    specimen: str = ""
    input: str = ""
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}

    @property
    def lacking(self) -> str:
        """What the ledger still needs to identify the source, empty once it has all."""
        match self.route, tuple(f"`{name}`" for name in self.route.needs if not getattr(self, name).strip()):
            case Route.PICTURE, _:
                return f"origin, as `#photograph`, `#scan`, `#render`, `#{Route.APPROXIMATED}` or `#{Route.PROCEDURAL}` behind its name says it"
            case _, ():
                return ""
            case _, unsaid:
                return f"{' and '.join(unsaid)}, as the `provenance` of its captures.json or source.json does"

    @classmethod
    def agreed(cls, *found: Self) -> Self:
        """The route and settings some pictures share, and each other name where all have one."""
        routes, shared = {origin.route for origin in found}, set.intersection(*(set(origin.settings.items()) for origin in found))
        texts = {name: dict.fromkeys(getattr(origin, name) for origin in found) for name in cls.__struct_fields__ if name not in {"route", "settings"}}
        return cls(route=routes.pop() if len(routes) == 1 else Route.PICTURE, settings=dict(sorted(shared)), **{name: ", ".join(held) for name, held in texts.items() if all(held)})


class Anchor(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A real `original`, whole or with one thing taken away: the `loss`, its `amount`, the just noticeable differences it makes and the attributes it lowers."""

    original: Name
    loss: Name
    amount: str = ""
    difference: NonNegative = 0.0
    attributes: Annotated[frozenset[Attribute], msgspec.Meta(min_length=1)]


class Source(Protocol):
    """One kind of thing a word can name. A new kind is such a class and a function in `KINDS` that recognizes it."""

    def described(self, medium: Medium, /) -> str:
        """Says what was read."""

    def shown(self, subject: str, form: "Outcome[Callable[[Design, str], Outcome[Drawing]]]", /) -> "Outcome[Evidence | Mapping[str, Drawing]]":
        """Gives its pictures, or a surface to draw for each piece by the name of its specimen."""


class Evidence(msgspec.Struct, frozen=True, kw_only=True):
    """The pictures of one source with their files, captured or drawn, and what reading or drawing them found. `said` holds the content of each captured file, the specimen it shows and all that is stated of it, before anything is worked out from that."""

    frames: tuple[tuple[Frame, Path], ...]
    identity: str
    provenance: Provenance
    said: tuple[tuple[str, str, object], ...] = ()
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

    def described(self, medium: Medium, /) -> str:
        """The files, how far the width of each can be trusted, and the views they show."""
        files, settings = grouped((path, frame) for frame, path in self.frames), self.provenance.settings
        (first, *rest), held = files, tuple(shown for shown, *_ in files.values())
        filmed = first.suffix.lower() in Clip.suffixes
        kind = "clip" if filmed and self.provenance.route is Route.PICTURE else self.provenance.route
        scanned = f" ({settings['resolution']} if a scanner wrote it)" if "resolution" in settings else ""
        views = ", ".join(dict.fromkeys("/".join(frame.names) for frame in held if frame.names))
        grounds = (
            (sum(Factor.WIDTH in frame.unknown for frame in held if medium.scaled), f"of unknown width{scanned}"),
            (sum(Factor.WIDTH in frame.estimated for frame in held), "estimated from the focus distance"),
        )
        parts = (
            f"clip of {len(files)} pictures from {first.name}" if held[0].moving and not filmed else f"{kind} {first.name}{f' and {len(rest)} more' if rest else ''}",
            spanned(held),
            *(ground if count == len(held) else f"{count} {ground}" for count, ground in grounds if count),
            views and f"showing {views}",
            settings.get("exposures"),
        )
        return ", ".join(filter(None, parts))

    @classmethod
    def joined(cls, parts: "tuple[Evidence, ...]", /) -> "Evidence":
        """Brings together several pieces, under the origin of the first and the inputs of all."""
        motion = grouped(chain.from_iterable(part.motion.items() for part in parts))
        return cls(
            frames=tuple(chain.from_iterable(part.frames for part in parts)),
            identity=parts[0].identity if len(parts) == 1 else content_hash(cls, *(part.identity for part in parts)).hex(),
            provenance=copy.replace(parts[0].provenance, input="\n".join(dict.fromkeys(part.provenance.input for part in parts))),
            faults=tuple(dict.fromkeys(chain.from_iterable(part.faults for part in parts))),
            omitted=tuple(chain.from_iterable(part.omitted for part in parts)),
            motion={name: max(shares) for name, shares in motion.items()},
        )


class Stated(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """What a person states of a thing: the word it stands beside, the meters both span and light from behind crosses, more names that count as recognizing it, and what it cannot show yet."""

    name: str = ""
    medium: Medium | None = None
    reference: str = ""
    width: Positive | None = None
    thickness: Positive | None = None
    families: frozenset[str] = frozenset()
    anchor: Anchor | None = None
    missing: str = ""


class Subject(Stated, frozen=True, kw_only=True):
    """A thing to compare. `word` names it again from any folder of any machine, and the path of its reference starts at `folder`."""

    word: str
    source: Source
    folder: Path = Path()


class Place(msgspec.Struct, frozen=True, kw_only=True):
    """Where a `word` leads from any folder: a file, or a folder with its `files`, and what is `said` behind the `#`."""

    path: Path
    word: str
    files: tuple[Path, ...] = ()
    said: str = ""

    @classmethod
    def of(cls, path: Path, said: str = "", /) -> Self:
        """Looks into a path, past hidden files."""
        files = sorted(file for file in path.iterdir() if not file.name.startswith(".")) if path.is_dir() else (path,)
        return cls(path=path, word="#".join(filter(None, (spelled(path), said))), files=tuple(files), said=said)


class Lookup(msgspec.Struct, frozen=True, kw_only=True):
    """Where words are looked up: from a `folder`, or by title in a `library`. `width` wins over a supplier, a scanner and a camera, a `rate` plays numbered pictures as a clip, `presets` lets materials joined by `+` name a design, and a row states the `provenance` of its candidate."""

    cache: Path
    folder: Path = Path()
    library: tuple[Path, ...] = ()
    presets: bool = False
    medium: Medium | None = None
    width: float | None = None
    rate: float | None = None
    provenance: Provenance = Provenance()

    def found(self, name: str, /) -> Outcome[Path]:
        """Finds a path from the folder, below a root of the library, or by the title of a folder there, `title/picture.tif`."""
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
                return Error(Fault.of(Reason.INVALID, name, f"It names {', '.join(map(str, several))}"))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _titles(library: tuple[Path, ...], /) -> Mapping[str, tuple[Path, ...]]:
    """Folders of a library by title, up to three levels deep."""
    return grouped((folder.name, folder) for folder in dict.fromkeys(folder for root in library for level in ("*/", "*/*/", "*/*/*/") for folder in root.glob(level)))


def spelled(path: Path, /) -> str:
    """Spells a path from the home folder where it lies below it, so another machine finds it too."""
    home = Path.home().resolve()
    return f"~/{path.relative_to(home)}" if path.is_relative_to(home) else str(path)
