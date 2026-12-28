"""Native registries for interface translations, manuals, presets, and command-line entry points."""

from base64 import b64decode
from collections.abc import Callable, Mapping
from functools import partial
import inspect
from itertools import count
from pathlib import Path
import re
import sys
from typing import Final, TYPE_CHECKING, TypeIs

import bpy
from expression import Error
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.text import visual_order
from rasm.addons.registration.lifetimes import scoped
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier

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
    and without patterns every operator opens the anchor of its key, and every setting the manual itself.
    """

    url: str
    patterns: tuple[tuple[str, str], ...] | None = None

    def declarations(self, addon: Addon, /) -> "Declarations":
        """Register the links."""
        category, prefix = addon.manifest.id.lower(), addon.manifest.prefix

        def hook() -> tuple[str, list[tuple[str, str]]]:
            operators = ((f"bpy.ops.{category}.{key}", f"#{key}") for key in dir(getattr(bpy.ops, category)))
            return self.url, list((*operators, (f"bpy.types.{prefix}*", ""), (f"bpy.types.*.{prefix}*", "")) if self.patterns is None else self.patterns)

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
                try:
                    value = decoder.decode(b64decode(document, validate=True))
                except (ValueError, msgspec.DecodeError) as error:
                    return Error(Fault.of(Reason.UNREADABLE, command, error))
                return ran(value, *rest)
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
            sys.stderr.write("".join(f"{fault.message}\n" for fault in answer.swap().default_value(())))
            status = answer.default_value(1)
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CliCommand", "ManualMap", "PresetPath", "Translations"]
