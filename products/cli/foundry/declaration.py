"""Font set declarations: families and ornament sets of faces, each face's original file, and the folders a set's originals, approvals, and builds live in."""

from collections import Counter
from functools import cached_property
from pathlib import Path
from typing import Annotated

from expression import Ok
import msgspec

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Name
from rasm.typography.faces.declaration import Face, Genres, OrnamentFace

# --- [TYPES] ----------------------------------------------------------------------------

# --- [FACES]


class _Text(Face, frozen=True, kw_only=True):
    """Text face of a declared family with the original file it is rebuilt from."""

    original: str


class _Ornament(OrnamentFace, frozen=True, kw_only=True):
    """Ornament face of a declared set with the original file it is rebuilt from."""

    original: str


type Faces = _Text | _Ornament

# --- [SETS]


class _Group(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, dict=True):
    """Named group of face tables under one original folder, each table naming a face's own fields."""

    name: Name
    original: str
    faces: Annotated[tuple[frozendict[str, object], ...], msgspec.Meta(min_length=1)]
    notes: str | None = None

    def _converted[T](self, model: type[T], /, **fields: object) -> tuple[T, ...]:
        return tuple(msgspec.convert(row | fields | {"family": self.name}, type=model) for row in self.faces)


class _Family(_Group, frozen=True, kw_only=True):
    """Text family under one genre, each face built from its table with the family's name and genre."""

    genre: Genres

    @cached_property
    def members(self) -> tuple[_Text, ...]:
        """Every face of the family in declaration order."""
        return self._converted(_Text, genre=msgspec.to_builtins(self.genre))


class _OrnamentSet(_Group, frozen=True, kw_only=True):
    """Ornament family, each face built from its table with the set's name."""

    @cached_property
    def members(self) -> tuple[_Ornament, ...]:
        """Every face of the set in declaration order."""
        return self._converted(_Ornament)


class FontSet(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, dict=True):
    """Declared font set: families, ornament sets, the shaping corpus, and the folder of approved shaping, both paths relative to the declaration."""

    name: Name
    corpus: str
    approvals: str = "shaping"
    families: tuple[_Family, ...]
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

    def selected(self, name: str | None = None, /) -> Outcome[tuple[Faces, ...]]:
        """Selects faces by set, family, typographic family, or PostScript name, in declaration order."""
        return Ok(self.faces if name in {None, self.name} else tuple(face for face in self.faces if name in {face.family, face.typographic, face.postscript})).filter_with(
            bool, lambda _: Fault.of(Reason.ABSENT, self.name, member=f"family or face {name}")
        )


class Declared(msgspec.Struct, frozen=True, kw_only=True):
    """Decoded font set with the folder its relative paths resolve against and the folder its builds write to."""

    set: FontSet
    root: Path
    output: Path

    @property
    def corpus(self) -> Path:
        """Shaping corpus file."""
        return self.root / self.set.corpus

    def original(self, face: Faces, /) -> Path:
        """Returns the original binary a face reads."""
        return self.root / next(group.original for group in self.set.groups if group.name == face.family) / face.original

    def approved(self, face: Faces, /) -> Path:
        """Returns the approved shaping of a face."""
        return self.root / self.set.approvals / f"{face.postscript}.json"

    def source(self, face: Faces, /) -> Path:
        """Returns the UFO output for a face."""
        return self.output / "source" / f"{face.postscript}.ufo"

    def binary(self, face: Faces, /) -> Path:
        """Returns the TrueType output for a face under its typographic family."""
        return self.output / face.typographic.replace(" ", "") / f"{face.postscript}.ttf"

    def check(self, face: Faces, /) -> Path:
        """Returns the check report for a face."""
        return self.output / "check" / f"{face.postscript}.json"

    def stamp(self, face: Faces, /) -> Path:
        """Returns the build stamp beside a face's binary."""
        return self.binary(face).with_suffix(".json")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Declared", "Faces", "FontSet"]
