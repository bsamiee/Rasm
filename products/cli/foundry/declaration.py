"""The declaration of a font set: families and ornament sets of faces, each face's original file, and the folder of approved shaping."""

from collections import Counter
from functools import cached_property
from typing import Annotated, Literal
lazy import copy

import msgspec
lazy from expression import Ok

from rasm.fonts.faces import Face, Genre, OrnamentFace, Proportions
from rasm.records.fields import Name
lazy from rasm.fonts.scripts.languages import Coverage
lazy from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

# --- [FACES]


class _Text(Face, frozen=True, kw_only=True):
    """Text face with the original it is built from, its path relative to the declaration."""

    original: str


class _Ornament(OrnamentFace, frozen=True, kw_only=True):
    """Ornament face with the original it is built from, its path relative to the declaration."""

    original: str


type Faces = _Text | _Ornament

# --- [SETS]


class _Group(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, dict=True):
    """Named group of faces under one folder of originals, each a table of a face's own fields."""

    name: Name
    original: str
    faces: Annotated[tuple[frozendict[str, object], ...], msgspec.Meta(min_length=1)]
    notes: str | None = None

    def _converted[T](self, kind: type[T], proportions: Proportions, /) -> tuple[T, ...]:
        base = msgspec.to_builtins(proportions)
        return tuple(
            msgspec.convert(
                row
                | ({"original": f"{self.original}/{original}"} if (original := row.get("original")) else {})
                | {"family": self.name, "proportions": base | msgspec.convert(row.get("proportions", {}), dict[str, object])},
                type=kind,
            )
            for row in self.faces
        )


class _Family(_Group, frozen=True, kw_only=True):
    """Text family starting from a genre's proportions, a text Naskh's by default, whose faces state the ones they change, and of the languages it sets."""

    genre: Genre = Genre.TEXT_NASKH
    languages: tuple[Literal["fa", "ar"], ...] = ("fa", "ar")

    @cached_property
    def members(self) -> tuple[_Text, ...]:
        """Every face of the family in declaration order, a Persian seven drawn as its turned eight over the original's own."""
        default = Coverage()
        coverage = copy.replace(
            default,
            languages=tuple(
                copy.replace(language, composites=tuple(copy.replace(sign, redrawn=sign.code == 0x06F7) for sign in language.composites))
                for tag in self.languages
                for language in default.languages
                if language.tag == tag
            ),
            excluded=default.excluded | {"Latin small capital N the originals hang a hamza sign on": frozenset({0x0274})},
        )
        return tuple(copy.replace(face, coverage=coverage) for face in self._converted(_Text, self.genre.proportions))


class _OrnamentSet(_Group, frozen=True, kw_only=True):
    """Ornament family."""

    @cached_property
    def members(self) -> tuple[_Ornament, ...]:
        """Every face of the set in declaration order."""
        return self._converted(_Ornament, OrnamentFace(family=self.name, style="Regular").proportions)


class FontSet(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, dict=True):
    """Declared font set: its families and ornament sets, a file of texts in place of the languages' own, and the folder of approved shaping, both paths relative to the declaration."""

    name: Name
    corpus: str | None = None
    approvals: str = "shaping"
    families: tuple[_Family, ...] = ()
    ornaments: tuple[_OrnamentSet, ...] = ()

    def __post_init__(self) -> None:
        """Refuses a group name or PostScript name declared twice.

        Raises:
            ValueError: If a group name or PostScript name repeats.
        """
        match tuple(name for name, count in Counter((*(group.name for group in self.groups), *(face.postscript for face in self.faces))).items() if count > 1):
            case ():
                return
            case repeated:
                raise ValueError(f"declared twice: {', '.join(repeated)}")

    @property
    def groups(self) -> tuple[_Family | _OrnamentSet, ...]:
        """Every family and ornament set in declaration order."""
        return (*self.families, *self.ornaments)

    @cached_property
    def faces(self) -> tuple[Faces, ...]:
        """Every text and ornament face in declaration order."""
        return tuple(*group.members for group in self.groups)

    def selected(self, *names: str) -> Outcome[tuple[Faces, ...]]:
        """Returns the faces of some families, families with their suffix, or PostScript names in declaration order, every face for no name.

        Returns:
            Ok(faces), `ABSENT` naming each name the set does not hold.
        """
        spelled = {face.postscript: {self.name, face.family, face.typographic, face.postscript} for face in self.faces}
        held = frozenset().union(*spelled.values())
        return accumulated(Ok(name).filter_with(held.__contains__, lambda name: Fault.of(Reason.ABSENT, self.name, member=f"family or face {name}")) for name in names).map(
            lambda known: tuple(face for face in self.faces if not known or not spelled[face.postscript].isdisjoint(known))
        )
