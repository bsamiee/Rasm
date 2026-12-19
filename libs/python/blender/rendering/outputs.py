"""Output name grammars, root containment, and versioned paths."""

from collections.abc import Callable, Mapping
from enum import auto, StrEnum
import functools
from itertools import chain, starmap
from pathlib import Path
import re
import string
from types import MappingProxyType
from typing import Annotated, Final, Self

from expression import Error, NOTHING, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Case

# --- [TYPES] ----------------------------------------------------------------------------

type Field = TextField | NumberField
type Part = Text | Field
type Width = Annotated[int, msgspec.Meta(ge=1, le=9)]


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
    width: Width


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
                case str(), str(), None if name in NumberKey:
                    return (
                        catch(lambda: msgspec.convert({"key": name, "width": msgspec.json.decode(spec, type=int)}, NumberField), exception=msgspec.DecodeError)()
                        .to_option()
                        .filter(lambda _: spec.isdigit())
                        .map(lambda field: (*literal, field))
                        .to_result_with(lambda: Fault.of(Reason.OUTSIDE, template, (name, spec, conversion), member="number fields with one positive ASCII width digit"))
                    )
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, template, (name, spec, conversion), member="known text fields or number fields with a width, without conversions"))

        def parsed(pieces: tuple[tuple[str, str | None, str | None, str | None], ...]) -> Outcome[Self]:
            return combined(
                lambda parts, *_: cls(parts=tuple(chain.from_iterable(parts))),
                accumulated(starmap(parted, pieces)),
                Ok(pieces[1:]).filter_with(
                    lambda later: all(SEPARATOR.search(text) for text, name, _, _ in later if name is not None),
                    functools.partial(Fault.of, Reason.OUTSIDE, template, member="fields separated by a non-word character or underscore"),
                ),
                Ok(tuple(dict.fromkeys((name, spec) for _, name, spec, _ in pieces if name is not None and name in NumberKey))).filter_with(
                    lambda counts: len(counts) == len({name for name, _ in counts}), functools.partial(Fault.of, Reason.OUTSIDE, template, member="one width per count field")
                ),
            )

        return catch(tuple, exception=ValueError)(string.Formatter().parse(template)).map_error(functools.partial(Fault.of, Reason.INVALID, template)).bind(parsed)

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
        patterns = self._patterns

        def spelled(part: Part) -> Outcome[str]:
            raw: str | int | None
            match part:
                case Text(text=text):
                    return Ok(text)
                case TextField(key=key):
                    raw = fields.texts.get(key)
                    value = option.of_optional(raw).filter(lambda held: patterns[part].fullmatch(held) is not None)
                case NumberField(key=key, width=width):
                    raw = fields.numbers.get(key)
                    value = option.of_optional(raw).filter(lambda count: key is NumberKey.FRAME or count >= 0).map(lambda count: f"{count:0{width + (count < 0)}d}")
            return written(part).or_else(value).to_result_with(lambda: Fault.of(Reason.OUTSIDE, f"{{{key}}}", raw, member=patterns[part].pattern))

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

    def _matched(self, found: re.Match[str]) -> Fields:
        parts = self.fields
        return Fields(
            texts={field.key: found[field.key] for field in parts if isinstance(field, TextField)}, numbers={field.key: int(found[field.key]) for field in parts if isinstance(field, NumberField)}
        )

    def parse(self, text: str) -> Outcome[Fields]:
        """Parses relative extensionless name, requiring repeated fields to agree."""
        return option.of_optional(self._grammar.fullmatch(text)).map(self._matched).to_result_with(functools.partial(Fault.of, Reason.OUTSIDE, type(self), text, member=self._grammar.pattern))

    def path(self, root: Path, fields: Fields, *, suffix: str | None = None, written: Callable[[Field], Option[str]] = lambda _: NOTHING) -> Outcome[Path]:
        """Composes path with its file suffix when one is given, refusing one resolving outside root."""
        return (
            self
            .compose(fields, written)
            .map(lambda text: root.joinpath(text if suffix is None else f"{text}{suffix}"))
            .map(lambda path: (path, path.resolve(), root.resolve()))
            .filter_with(lambda paths: paths[1].is_relative_to(paths[2]), lambda paths: Fault.of(Reason.OUTSIDE, paths[2], paths[1], member="paths beneath it"))
            .map(lambda paths: paths[0])
        )

    def next_version(self, root: Path, fields: Fields | tuple[Fields, ...], *, stem_suffixes: tuple[str, ...] = ()) -> int:
        """Finds the next version free across every supplied selection in one directory traversal."""
        selections = tuple(
            (selection.texts.items(), {key: count for key, count in selection.numbers.items() if key not in {NumberKey.VERSION, NumberKey.FRAME}}.items())
            for selection in ((fields,) if isinstance(fields, Fields) else fields)
        )

        def spellings(file: Path) -> set[str]:
            relative = file.relative_to(root)
            stem = relative.with_suffix("").as_posix()
            suffixed = {text.removesuffix(suffix) for text in (stem, relative.as_posix()) for suffix in stem_suffixes if suffix and text.endswith(suffix)}
            return {stem, *suffixed}

        return 1 + max(
            (
                name.numbers[NumberKey.VERSION]
                for file in root.rglob("*")
                if file.is_file()
                for text in spellings(file)
                if (found := self._grammar.fullmatch(text)) is not None
                for name in (self._matched(found),)
                if NumberKey.VERSION in name.numbers and any(texts <= name.texts.items() and numbers <= name.numbers.items() for texts, numbers in selections)
            ),
            default=0,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def stepped(text: str, offset: int) -> Option[str]:
    """Steps version tokens matching last version, keeping token widths."""
    return (
        option
        .of_optional(next(reversed(VERSION.findall(text)), None))
        .map(int)
        .filter(lambda last: last + offset >= 0)
        .map(lambda last: VERSION.sub(lambda found: found[0].removesuffix(found[1]) + f"{last + offset:0{len(found[1])}d}" if int(found[1]) == last else found[0], text))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Field", "Fields", "NumberField", "NumberKey", "Output", "OutputName", "Text", "TextField", "TextKey", "stepped"]
