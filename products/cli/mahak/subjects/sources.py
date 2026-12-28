"""What a word can name: a source by its origin and what it shows, pictures it holds or surfaces still to draw, and the subject a study makes of it."""

from collections import Counter
from collections.abc import Callable, Mapping
import copy
from itertools import chain
from pathlib import Path
from typing import Annotated, Protocol, TYPE_CHECKING

from expression import Ok
import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.shots import Scale
from rasm.rasters.files.clips import Clip
from rasm.records.faults import Outcome
from rasm.records.fields import Name, NonNegative
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

if TYPE_CHECKING:
    from rasm.mahak.rendering.drawings import Drawing
    from rasm.mahak.subjects.surfaces import Design

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ORIGINS]


class Route(FieldEnum):
    """How a thing reached its pictures, each way open to different losses, with what of its origin the ledger needs stated. Its file is all the revision a render or a downloaded map set has, and Mahak renders the maps."""

    PICTURE = "picture", ()
    PHOTOGRAPH = "photograph", ("producer", "output_transform")
    SCAN = "scan", ("producer", "output_transform")
    MAPS = "maps", ("producer",)
    RENDER = "render", ("renderer", "output_transform")
    CPU = "cpu", ("producer", "revision", "renderer", "output_transform")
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
        return (
            ("origin, as `#photograph`, `#scan` or `#render` behind its name says it",)
            if self.route is Route.PICTURE
            else (f"{unsaid}, as the `provenance` of a captures.json does",)
            if unsaid
            else ()
        )

    def filled(self, *found: "Provenance") -> "Provenance":
        """Fills what it leaves out from what the files themselves say, as far as every one of them says it."""
        routes, first = {origin.route for origin in found}, next(iter(found), Provenance())
        told = {name: tuple(getattr(origin, name) for origin in found) for name in ("producer", "renderer", "output_transform") if not getattr(self, name)}
        settings = {name: text for name, text in first.settings.items() if all(origin.settings.get(name) == text for origin in found)}
        return copy.replace(
            self,
            route=first.route if self.route is Route.PICTURE and len(routes) == 1 else self.route,
            settings={**settings, **self.settings},
            **{name: ", ".join(dict.fromkeys(texts)) for name, texts in told.items() if all(texts)},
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
    """One kind of thing a word can name. A module with such a class, and a function that recognizes it by its files, adds a kind once the catalog lists that function."""

    def described(self, medium: Medium | None, /) -> str:
        """Says in a few words what was read, graded as a medium."""

    @property
    def lacking(self) -> tuple[str, ...]:
        """What the ledger still needs of its origin."""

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

    @property
    def lacking(self) -> tuple[str, ...]:
        """What the ledger still needs of its origin."""
        return self.provenance.lacking

    def shown(self, _subject: str, _form: object, /) -> "Outcome[Evidence]":
        """Gives the pictures as they are."""
        return Ok(self)

    def described(self, medium: Medium | None, /) -> str:
        """The files, the meters they span with how far a width nobody states can be trusted, and the views they show."""
        settings, files = self.provenance.settings, tuple(reversed({path: frame for frame, path in reversed(self.frames)}.items()))
        first, held = files[0][0], tuple(frame for _, frame in files)
        unknown = " ".join(("of unknown width", *(f"({settings[name]} if a scanner wrote it)" for name in ("resolution",) if name in settings)))
        known = {Scale.STATED: "", Scale.ESTIMATED: "estimated from the focus distance", Scale.ASSUMED: "assumed"}
        filmed = first.suffix.lower() in Clip.suffixes
        kind = "clip" if self.provenance.route is Route.PICTURE and filmed else self.provenance.route
        widths = sorted(frame.width for frame in held if frame.width is not None)
        grounds = Counter(filter(None, (known[frame.scale] if frame.width is not None else unknown if medium is None or medium.scaled else "" for frame in held)))
        return ", ".join((
            f"clip of {len(files)} pictures from {first.name}" if held[0].index is not None and not filmed else f"{kind} {first.name}{f' and {len(files) - 1} more' if len(files) > 1 else ''}",
            *(f"{' to '.join(dict.fromkeys(f'{width:.3g}' for width in (widths[0], widths[-1])))} m across" for _ in widths[:1]),
            *(ground if count == len(files) else f"{count} {ground}" for ground, count in grounds.items()),
            *(f"showing {', '.join(views)}" for views in (dict.fromkeys("/".join(frame.names) for frame in held if frame.view is not None),) if views),
            *filter(None, (settings.get("exposures"),)),
        ))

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
