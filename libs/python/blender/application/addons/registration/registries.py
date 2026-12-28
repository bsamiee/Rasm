"""Native registries for interface translations, manuals, presets, and command-line entry points."""

from base64 import b64decode
from collections.abc import Callable, Iterator, Mapping
from functools import cache, partial
import inspect
from itertools import count
from pathlib import Path
import re
import sys
from typing import Final, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.text import visual_order
from rasm.addons.registration.lifetimes import scoped
from rasm.datablocks.rna.structs import rna_definition
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.iterables import reachable

if TYPE_CHECKING:
    from rasm.addons.registration.declarations import Declarations

# --- [VALUES] ---------------------------------------------------------------------------

_FIELD: Final = re.compile(r"\{\{|\}\}|\{([^{}!:]*)([^{}]*)\}|%[-+ #0]*[\d.*]*[a-zA-Z%]")

# --- [TYPES] ----------------------------------------------------------------------------


class Translations(msgspec.Struct, frozen=True, kw_only=True):
    """Interface text in other languages, by locale and then by context and English text.

    Persian, Arabic and Hebrew are written as they are read. Each text registers in the order Blender draws its letters.
    """

    table: Mapping[str, Mapping[tuple[str, str], str]]

    def declarations(self, addon: Addon, /) -> "Declarations":
        """Register the translations under the extension package."""
        table = {locale: {entry: _drawn_order(text) for entry, text in entries.items()} for locale, entries in self.table.items()}
        return (scoped(addon.package, partial(bpy.app.translations.register, addon.package, table), lambda _: bpy.app.translations.unregister(addon.package)),)


class ManualMap(msgspec.Struct, frozen=True, kw_only=True):
    """Manual pages Online Manual opens for the extension's operators and settings.

    `url` is the address of the manual. Each pattern joins a page or anchor to an RNA path (`bpy.ops.<id>.<key>`, `bpy.types.<class>.<property>`),
    and without patterns every operator opens the anchor of its key.
    """

    url: str
    patterns: tuple[tuple[str, str], ...] | None = None

    def declarations(self, addon: Addon, /) -> "Declarations":
        """Register the links."""

        def hook() -> tuple[str, list[tuple[str, str]]]:
            return self.url, list(self.patterns) if self.patterns is not None else manual_patterns(addon)

        return (scoped(self.url, partial(bpy.utils.register_manual_map, hook), lambda _: bpy.utils.unregister_manual_map(hook)),)


class PresetPath(msgspec.Struct, frozen=True, kw_only=True):
    """Folder holding a `presets` folder of stock presets, the extension's own by default."""

    folder: Path | None = None

    def declarations(self, addon: Addon, /) -> "Declarations":
        """Add the folder to the ones Blender searches."""
        target = str(self.folder or addon.installed)
        return (scoped(target, partial(bpy.utils.register_preset_path, target), lambda owned: owned and bpy.utils.unregister_preset_path(target)),)


class CliCommand[A](msgspec.Struct, frozen=True, kw_only=True):
    """Command that `blender --command <id>_<key>` runs, returning its exit status.

    `decoder` reads the first argument as a base64 JSON record, or is a function of them all, `Ok` for the arguments as they are.
    `run` takes the arguments after a record where it declares a second parameter. They are refused otherwise.
    """

    key: Identifier
    decoder: msgspec.json.Decoder[A] | Callable[[tuple[str, ...]], Outcome[A]]
    run: Callable[[A], Outcome[int]] | Callable[[A, tuple[str, ...]], Outcome[int]]

    def declarations(self, addon: Addon, /) -> "Declarations":
        """Register the command under the extension's prefix."""
        command = addon.identifier(self.key)
        return (scoped(command, partial(bpy.utils.register_cli_command, command, partial(self.traced, addon, command)), bpy.utils.unregister_cli_command),)

    def executed(self, command: str, arguments: list[str], /) -> Outcome[int]:
        """Decodes at the native boundary and returns the command's status or error."""

        def ran(value: A, *rest: str) -> Outcome[int]:
            if _takes_rest(self.run):
                return self.run(value, rest)
            return Error(Fault.of(Reason.OUTSIDE, command, rest, member="no further arguments")) if rest else self.run(value)

        match self.decoder, arguments:
            case msgspec.json.Decoder() as decoder, [document, *rest]:
                return _decoded_arg(decoder, command, document).bind(lambda value: ran(value, *rest))
            case msgspec.json.Decoder(), _:
                return Error(Fault.of(Reason.ABSENT, command, member="arguments"))
            case decode, _:
                return decode(tuple(arguments)).bind(ran)

    def traced(self, addon: Addon, command: str, arguments: list[str], /) -> int:
        """Run the command under its own log, write its faults to standard error and return its exit status."""
        log = addon.log
        with log.commanded(command):
            answer = log.traced(command, partial(self.executed, command, arguments))
            log.faults(answer)
            status = answer.default_with(_refused)
            log.logger.info("Command ended", status=status)
            return status


# --- [OPERATIONS] -----------------------------------------------------------------------


def _drawn_order(text: str, /) -> str:
    """Orders a right-to-left text as it is drawn, its format fields whole and numbered, as they change places."""
    numbers = count()

    def isolated(field: re.Match[str]) -> str:
        if field[0] in {"{{", "}}"}:
            return field[0]
        whole = field[0] if field[1] is None else f"{{{field[1] or next(numbers)}{field[2]}}}"
        return f"\N{LEFT-TO-RIGHT ISOLATE}{whole}\N{POP DIRECTIONAL ISOLATE}"

    return text if visual_order(text) == text else visual_order(_FIELD.sub(isolated, text))


def _takes_rest[A](run: Callable[[A], Outcome[int]] | Callable[[A, tuple[str, ...]], Outcome[int]], /) -> TypeIs[Callable[[A, tuple[str, ...]], Outcome[int]]]:
    return len(inspect.signature(run).parameters) > 1


def _decoded_arg[T](decoder: msgspec.json.Decoder[T], subject: str, text: str, /) -> Outcome[T]:
    """Decodes a base64-encoded JSON command argument, returning an `UNREADABLE` fault on malformed input."""
    try:
        payload = b64decode(text, validate=True)
        return Ok(decoder.decode(payload))
    except (ValueError, msgspec.DecodeError) as error:
        return Error(Fault.of(Reason.UNREADABLE, subject, error))


def _refused(faults: tuple[Fault, ...], /) -> int:
    """Writes command faults to stderr, returning the failing exit code."""
    sys.stderr.write("".join(f"{fault.message}\n" for fault in faults))
    return 1


def manual_patterns(addon: Addon, /) -> list[tuple[str, str]]:
    """Return the patterns of the extension's operators, each opening the anchor of its key, and of its settings, opening the manual itself."""
    category, prefix, group = addon.manifest.id.lower(), addon.manifest.prefix, rna_definition(bpy.types.PropertyGroup)

    def grouped(struct: bpy.types.Struct) -> bool:
        return struct.base == group

    attached = tuple(target for identifier, target in _walked((rna_definition(bpy.types.BlendData),), lambda _: True) if addon.owns(identifier) and grouped(target))
    owned = addon.preferences(bpy.types.AddonPreferences).map(rna_definition).to_list()
    nested = tuple(target for _, target in _walked((*attached, *owned), grouped) if grouped(target))
    return [
        *((f"bpy.ops.{category}.{key}", f"#{key}") for key in dir(getattr(bpy.ops, category))),
        *((f"bpy.types.{identifier.lower()}.*", "") for identifier in dict.fromkeys(struct.identifier for struct in (*owned, *attached, *nested))),
        (f"bpy.types.{prefix}*", ""),
        (f"bpy.types.*.{prefix}*", ""),
    ]


def _walked(starts: tuple[bpy.types.Struct, ...], followed: Callable[[bpy.types.Struct], bool], /) -> Iterator[tuple[str, bpy.types.Struct]]:
    @cache
    def links(struct: bpy.types.Struct) -> tuple[tuple[str, bpy.types.Struct], ...]:
        return tuple((prop.identifier, target) for prop in struct.properties if isinstance(prop, bpy.types.PointerProperty | bpy.types.CollectionProperty) and (target := prop.fixed_type) is not None)

    structs = reachable(starts, lambda struct: (target for _, target in links(struct) if followed(target)))
    return (link for struct in structs for link in links(struct))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CliCommand", "ManualMap", "PresetPath", "Translations"]
