"""Output name grammars, root containment, and versioned paths."""

from collections.abc import Callable, Iterable, Mapping
from enum import auto, StrEnum
import functools
from itertools import chain, starmap
from pathlib import Path
import re
import string
from types import MappingProxyType
from typing import Annotated, Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Case

# --- [TYPES] ----------------------------------------------------------------------------

type Field = TextField | NumberField
type Part = Text | Field


class TextKey(StrEnum):
    """Text field of output name, valued by its template token."""

    PROJECT = auto()
    SHOT = auto()
    SCENE = auto()
    LAYER = auto()
    CAMERA = auto()
    PASS = auto()
    OUTPUT = auto()
    FILE = auto()
    DATE = auto()


class NumberKey(StrEnum):
    """Number field of output name, valued by its template token."""

    VERSION = auto()
    FRAME = auto()
    ORDER = auto()


class Output(StrEnum):
    """Output class with own file format, valued by its output field text."""

    BEAUTY = auto()
    DATA = auto()
    MATTE = auto()
    PREVIEW = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

BRACES: Final = re.compile(r"[{}\x00]")
SEPARATOR: Final = re.compile(r"[\W_]")
VERSION: Final = re.compile(r"(?i)(?<![^\W\d_])(?:version|v)[._]?(\d+)")

# --- [MODELS] ---------------------------------------------------------------------------


class Text(Case, frozen=True, kw_only=True):
    """Literal text."""

    text: str


class TextField(Case, frozen=True, kw_only=True):
    """Text field."""

    key: TextKey


class NumberField(Case, frozen=True, kw_only=True):
    """Number field zero-padded to width."""

    key: NumberKey
    width: Annotated[int, msgspec.Meta(ge=1, le=9)]


class Fields(msgspec.Struct, frozen=True, kw_only=True):
    """Output name field values."""

    texts: Mapping[TextKey, str] = MappingProxyType({})
    numbers: Mapping[NumberKey, int] = MappingProxyType({})


class OutputName(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Literal text and fields in path order."""

    parts: tuple[Part, ...]

    @classmethod
    def of(cls, template: str) -> Outcome[Self]:
        """Parses `{word}` and `{count:width}` fields, refusing braces in text, unknown fields, unseparated fields, and one count at two widths."""

        def parted(text: str, name: str | None, spec: str | None, conversion: str | None) -> Outcome[tuple[Part, ...]]:
            literal: tuple[Part, ...] = (Text(text=text),) if text else ()
            match name, spec, conversion:
                case _ if BRACES.search(text):
                    return Error(Fault.of(Reason.OUTSIDE, template, text, member="literal text without braces or NUL"))
                case None, _, _:
                    return Ok(literal)
                case str(), "", None if name in TextKey:
                    return Ok((*literal, TextField(key=TextKey(name))))
                case str(), str(), None if name in NumberKey and len(spec) == 1 and "1" <= spec <= "9":
                    return Ok((*literal, NumberField(key=NumberKey(name), width=int(spec))))
                case str(), str(), None if name in NumberKey:
                    return Error(Fault.of(Reason.OUTSIDE, template, (name, spec, conversion), member="number fields with one positive ASCII width digit"))
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, template, (name, spec, conversion), member="known text fields or number fields with a width, without conversions"))

        try:
            pieces = tuple(string.Formatter().parse(template))
        except ValueError as error:
            return Error(Fault.of(Reason.INVALID, template, error))
        return combined(
            lambda parts, *_: cls(parts=tuple(chain.from_iterable(parts))),
            accumulated(starmap(parted, pieces)),
            Ok(pieces[1:]).filter_with(
                lambda later: all(name is None or SEPARATOR.search(text) for text, name, _, _ in later),
                functools.partial(Fault.of, Reason.OUTSIDE, template, member="fields separated by a non-word character or underscore"),
            ),
            Ok({(name, spec) for _, name, spec, _ in pieces if name is not None and name in NumberKey}).filter_with(
                lambda counts: len(counts) == len({name for name, _ in counts}), functools.partial(Fault.of, Reason.OUTSIDE, template, member="one width per count field")
            ),
        )

    @functools.cached_property
    def fields(self) -> frozenset[Field]:
        """Text and number fields in template."""
        return frozenset(part for part in self.parts if not isinstance(part, Text))

    @functools.cached_property
    def keys(self) -> frozenset[TextKey | NumberKey]:
        """Keys of the text and number fields in template."""
        return frozenset(part.key for part in self.fields)

    @functools.cached_property
    def _patterns(self) -> dict[Field, re.Pattern[str]]:
        """Value patterns keyed by field with template separators excluded."""
        excluded = re.escape("".join(dict.fromkeys((*[char for part in self.parts if isinstance(part, Text) for char in part.text if not char.isalnum()], "/", "\\"))))

        def pattern(part: Field) -> re.Pattern[str]:
            match part:
                case TextField(key=TextKey.OUTPUT):
                    return re.compile("|".join(Output))
                case TextField(key=TextKey.DATE):
                    return re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
                case TextField():
                    return re.compile(rf'[^\x00-\x1f"*:<>?|{excluded}]+')
                case NumberField(key=key, width=width):
                    digits = rf"[0-9]{{{width}}}|[1-9][0-9]{{{width},}}"
                    return re.compile(rf"-?(?:{digits})" if key is NumberKey.FRAME else digits)

        return {part: pattern(part) for part in self.fields}

    def compose(self, fields: Fields, written: Callable[[Field], Option[str]] = lambda _: NOTHING) -> Outcome[str]:
        """Composes name, accumulating field refusals."""

        def spelled(part: Part) -> Outcome[str]:
            raw: str | int | None
            match part:
                case Text(text=literal):
                    return Ok(literal)
                case TextField() | NumberField() if isinstance(override := written(part), Some):
                    return Ok(override.value)
                case TextField(key=key):
                    raw = text = fields.texts.get(key)
                case NumberField(key=key, width=width):
                    raw = count = fields.numbers.get(key)
                    text = _padded(width, count) if count is not None else None
            pattern = self._patterns[part]
            return option.of_optional(text).filter(lambda value: pattern.fullmatch(value) is not None).to_result_with(lambda: Fault.of(Reason.OUTSIDE, f"{{{key}}}", raw, member=pattern.pattern))

        return accumulated(map(spelled, self.parts)).map("".join)

    @functools.cached_property
    def _grammar(self) -> re.Pattern[str]:
        patterns = self._patterns
        first = {part: index for index, part in reversed(tuple(enumerate(self.parts))) if not isinstance(part, Text)}

        def named(index: int, part: Part) -> str:
            match part:
                case Text(text=literal):
                    return re.escape(literal)
                case TextField() | NumberField():
                    return f"(?P<{part.key}>{patterns[part].pattern})" if first[part] == index else f"(?P={part.key})"

        return re.compile("".join(starmap(named, enumerate(self.parts))))

    def parse(self, text: str) -> Outcome[Fields]:
        """Parses relative extensionless name, requiring repeated fields to agree."""
        match self._grammar.fullmatch(text):
            case None:
                return Error(Fault.of(Reason.OUTSIDE, type(self), text, member=self._grammar.pattern))
            case found:
                return Ok(
                    Fields(
                        texts={field.key: found[field.key] for field in self.fields if isinstance(field, TextField)},
                        numbers={field.key: int(found[field.key]) for field in self.fields if isinstance(field, NumberField)},
                    )
                )

    def path(self, root: Path, fields: Fields, *, suffix: str | None = None, written: Callable[[Field], Option[str]] = lambda _: NOTHING) -> Outcome[Path]:
        """Composes path with its file suffix when one is given, refusing one resolving outside root."""

        def located(text: str) -> Outcome[Path]:
            path = root / f"{text}{suffix or ''}"
            resolved, base = path.resolve(), root.resolve()
            return Ok(path).filter_with(lambda _: resolved.is_relative_to(base), lambda _: Fault.of(Reason.OUTSIDE, base, resolved, member="paths beneath it"))

        return self.compose(fields, written).bind(located)

    def next_version(self, root: Path, fields: Fields | Iterable[Fields], *, stem_suffixes: tuple[str, ...] = ()) -> int:
        """Finds the next version free across every supplied selection in one directory traversal."""
        keys = self.keys
        ignored = {NumberKey.VERSION, NumberKey.FRAME}
        widths = {field.key: field.width for field in self.fields if isinstance(field, NumberField) and field.key not in ignored}
        selections = tuple(
            (*selection.texts.items(), *((key, _padded(widths[key], count)) for key, count in selection.numbers.items() if key in widths))
            for selection in ((fields,) if isinstance(fields, Fields) else fields)
            if selection.texts.keys() <= keys and selection.numbers.keys() - ignored <= widths.keys()
        )
        if NumberKey.VERSION not in keys or not selections:
            return 1

        def spellings(file: Path) -> set[str]:
            relative = file.relative_to(root)
            stem = relative.with_suffix("").as_posix()
            return {stem, *(text.removesuffix(suffix) for text in (stem, relative.as_posix()) for suffix in stem_suffixes if suffix and text.endswith(suffix))}

        return 1 + max(
            (
                int(found[NumberKey.VERSION])
                for file in root.rglob("*")
                if file.is_file()
                for text in spellings(file)
                if (found := self._grammar.fullmatch(text)) is not None
                if any(all(found[key] == value for key, value in selection) for selection in selections)
            ),
            default=0,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _padded(width: int, count: int) -> str:
    return f"{count:0{width + (count < 0)}d}"


def stepped(text: str, offset: int) -> Option[str]:
    """Steps version tokens matching last version, keeping token widths."""
    return (
        option
        .of_optional(next(reversed(VERSION.findall(text)), None))
        .map(int)
        .filter(lambda last: last + offset >= 0)
        .map(lambda last: VERSION.sub(lambda found: found[0].removesuffix(found[1]) + _padded(len(found[1]), last + offset) if int(found[1]) == last else found[0], text))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Field", "Fields", "NumberField", "NumberKey", "Output", "OutputName", "Text", "TextField", "TextKey", "stepped"]
