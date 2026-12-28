"""Native registries for interface translations, manuals, presets, and command-line entry points."""

from base64 import b64decode
from collections.abc import Callable, Iterator, Mapping
from functools import cache, partial
from pathlib import Path
import sys
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import scoped, Tier
from rasm.datablocks.rna.structs import rna_definition
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.traversal import reachable

if TYPE_CHECKING:
    from rasm.addons.registration.declarations import Acquisitions

# --- [TYPES] ----------------------------------------------------------------------------


class Translations(msgspec.Struct, frozen=True, kw_only=True):
    """Interface text translations registered under extension package."""

    table: Mapping[str, Mapping[tuple[str, str], str]]

    def acquisitions(self, identity: Identity, /) -> "Acquisitions":
        """Register the extension translation dictionaries."""
        table = {locale: dict(entries) for locale, entries in self.table.items()}
        return _registered(identity.package, partial(bpy.app.translations.register, identity.package, table), lambda _: bpy.app.translations.unregister(identity.package))


class ManualMap(msgspec.Struct, frozen=True, kw_only=True):
    """Online manual URL mapping hook registered via `bpy.utils.register_manual_map`."""

    hook: Callable[[], tuple[str, list[tuple[str, str]]]]
    subject: str = "manual_map"

    def acquisitions(self, _identity: Identity, /) -> "Acquisitions":
        """Register manual links for the extension."""
        hook = partial(self.hook)
        return _registered(self.subject, partial(bpy.utils.register_manual_map, hook), lambda _: bpy.utils.unregister_manual_map(hook))


class PresetPath(msgspec.Struct, frozen=True, kw_only=True):
    """Preset directory root registered via `bpy.utils.register_preset_path`, defaulting to the extension's installed folder."""

    folder: Option[Path] = NOTHING

    def acquisitions(self, identity: Identity, /) -> "Acquisitions":
        """Expose the preset directory during registration."""
        target = str(self.folder.default_with(lambda: identity.installed))
        return _registered(target, partial(bpy.utils.register_preset_path, target), lambda owned: owned and bpy.utils.unregister_preset_path(target))


class CliCommand[A](msgspec.Struct, frozen=True, kw_only=True):
    """Native Blender command with a JSON record or a decoder over the complete argument list."""

    key: Identifier
    decoder: msgspec.json.Decoder[A] | Callable[[tuple[str, ...]], Outcome[tuple[A, tuple[str, ...]]]]
    run: Callable[[A, tuple[str, ...]], Outcome[int]]

    @classmethod
    def native(cls, key: Identifier, run: Callable[[tuple[str, ...]], Outcome[int]], /) -> "CliCommand[tuple[str, ...]]":
        """Passes the exact native arguments to a command without a record decoder."""
        return CliCommand(key=key, decoder=lambda args: Ok((args, ())), run=lambda args, _trailing: run(args))

    def acquisitions(self, identity: Identity, /) -> "Acquisitions":
        """Builds the prefixed command acquisition, stderr holding command faults."""
        command = identity.identifier(self.key)
        return _registered(command, partial(bpy.utils.register_cli_command, command, partial(self.traced, identity, command)), bpy.utils.unregister_cli_command)

    def executed(self, command: str, arguments: list[str], /) -> Outcome[int]:
        """Decodes at the native boundary and returns the command's status or error."""
        match self.decoder, arguments:
            case msgspec.json.Decoder() as decoder, [document, *trailing]:
                return _decoded_arg(decoder, command, document).bind(lambda value: self.run(value, tuple(trailing)))
            case msgspec.json.Decoder(), _:
                return Error(Fault.of(Reason.ABSENT, command, member="arguments"))
            case decode, _:
                return decode(tuple(arguments)).bind(lambda request: self.run(*request))

    def traced(self, identity: Identity, command: str, arguments: list[str], /) -> int:
        """Runs the command instrumented as its own program, logging faults and returning its exit status."""
        telemetry = identity.telemetry
        with telemetry.commanded(command):
            answer = telemetry.spanned(command, partial(self.executed, command, arguments))
            telemetry.faulted(answer)
            status = answer.default_with(_refused)
            telemetry.logger.info("Command ended", status=status)
            return status


# --- [OPERATIONS] -----------------------------------------------------------------------


def _registered[H](subject: str, enter: Callable[[], H], leave: Callable[[H], object], /) -> "Acquisitions":
    return ((Tier.REGISTRIES, scoped(subject, enter, leave)),)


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


def mapped(identity: Identity, website: str, /) -> tuple[str, list[tuple[str, str]]]:
    """Returns website with extension operator, type, and property patterns for Blender's Online Manual."""
    category, prefix, group = identity.manifest.id.lower(), identity.manifest.prefix, rna_definition(bpy.types.PropertyGroup)

    def grouped(struct: bpy.types.Struct) -> bool:
        return struct.base == group

    attached = tuple(target for identifier, target in _walked((rna_definition(bpy.types.BlendData),), lambda _: True) if identity.owns(identifier) and grouped(target))
    owned = identity.preferences(bpy.types.AddonPreferences).map(rna_definition).to_list()
    nested = tuple(target for _, target in _walked((*attached, *owned), grouped) if grouped(target))
    return website, [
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
