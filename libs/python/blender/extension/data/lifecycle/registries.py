"""Native registries for interface translations, manuals, presets, and command-line entry points."""

from base64 import b64decode
from collections import deque
from collections.abc import Callable, Mapping
from functools import partial
from itertools import starmap
from pathlib import Path
import sys

import bpy
from expression import Error, NOTHING, Ok, Option, option
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ..rna.paths import rna_definition
from .acquisitions import Scope, scoped, Tier
from .identity import Identity, Key

# --- [MODELS] ---------------------------------------------------------------------------


class Translations(msgspec.Struct, frozen=True, kw_only=True):
    """Interface text translations registered under extension package."""

    table: Mapping[str, Mapping[tuple[str, str], str]]

    def acquisitions(self, identity: Identity, /) -> tuple[Scope, ...]:
        """Builds the registry acquisition holding the table under the extension package."""
        table = {locale: dict(entries) for locale, entries in self.table.items()}
        return ((Tier.REGISTRIES, scoped(identity.package, partial(bpy.app.translations.register, identity.package, table), lambda _: bpy.app.translations.unregister(identity.package))),)


class ManualMap(msgspec.Struct, frozen=True, kw_only=True):
    """Online manual URL mapping hook registered via `bpy.utils.register_manual_map`."""

    hook: Callable[[], tuple[str, list[tuple[str, str]]]]
    subject: str = "manual_map"

    def acquisitions(self, _identity: Identity, /) -> tuple[Scope, ...]:
        """Builds the registry acquisition holding the manual map hook until scope exit."""
        return ((Tier.REGISTRIES, scoped(self.subject, partial(bpy.utils.register_manual_map, self.hook), lambda _: bpy.utils.unregister_manual_map(self.hook))),)


class PresetPath(msgspec.Struct, frozen=True, kw_only=True):
    """Preset directory root registered via `bpy.utils.register_preset_path`, defaulting to the extension's installed folder."""

    folder: Option[Path] = NOTHING

    def acquisitions(self, identity: Identity, /) -> tuple[Scope, ...]:
        """Builds the registry acquisition holding the preset path until scope exit."""
        target = str(self.folder.default_with(lambda: identity.installed))
        return ((Tier.REGISTRIES, scoped(target, partial(bpy.utils.register_preset_path, target), lambda _: bpy.utils.unregister_preset_path(target))),)


class CliCommand[A](msgspec.Struct, frozen=True, kw_only=True):
    """Native Blender command with a JSON record or a decoder over the complete argument list."""

    key: Key
    decoder: msgspec.json.Decoder[A] | Callable[[tuple[str, ...]], Outcome[tuple[A, tuple[str, ...]]]]
    run: Callable[[A, tuple[str, ...]], Outcome[int]]

    @classmethod
    def native(cls, key: Key, run: Callable[[tuple[str, ...]], Outcome[int]], /) -> "CliCommand[tuple[str, ...]]":
        """Passes the exact native arguments to a command without a record decoder."""
        return CliCommand(key=key, decoder=lambda args: Ok((args, ())), run=lambda args, _trailing: run(args))

    def acquisitions(self, identity: Identity, /) -> tuple[Scope, ...]:
        """Builds the prefixed command acquisition, stderr holding command faults."""
        command = identity.identifier(self.key)
        return ((Tier.REGISTRIES, scoped(command, partial(bpy.utils.register_cli_command, command, partial(self.traced, identity, command)), bpy.utils.unregister_cli_command)),)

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
        with identity.telemetry.commanded(command):
            answer = identity.telemetry.spanned(command, partial(self.executed, command, arguments))
            identity.telemetry.faulted(answer)
            status = answer.default_with(_refused)
            identity.telemetry.logger.info("Command ended", status=status)
            return status


# --- [OPERATIONS] -----------------------------------------------------------------------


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

    attached = tuple(target for identifier, target in walked((rna_definition(bpy.types.BlendData),), lambda _: True) if identity.owns(identifier) and grouped(target))
    owned = identity.preferences(bpy.types.AddonPreferences).map(rna_definition).to_list()
    nested = tuple(target for _, target in walked((*attached, *owned), grouped) if grouped(target))
    return website, [
        *((f"bpy.ops.{category}.{key}", f"#{key}") for key in dir(getattr(bpy.ops, category))),
        *((f"bpy.types.{identifier.lower()}.*", "") for identifier in dict.fromkeys(struct.identifier for struct in (*owned, *attached, *nested))),
        (f"bpy.types.{prefix}*", ""),
        (f"bpy.types.*.{prefix}*", ""),
    ]


def walked(starts: tuple[bpy.types.Struct, ...], followed: Callable[[bpy.types.Struct], bool], /) -> tuple[tuple[str, bpy.types.Struct], ...]:
    """Returns identifier and fixed target of each pointer and collection property breadth-first."""
    seen, frontier = {start.identifier for start in starts}, deque(starts)

    def take() -> bpy.types.Struct | None:
        return frontier.popleft() if frontier else None

    def followed_edge(name: str, target: bpy.types.Struct, /) -> tuple[str, bpy.types.Struct]:
        if target.identifier not in seen and followed(target):
            seen.add(target.identifier)
            frontier.append(target)
        return name, target

    return tuple(
        starmap(
            followed_edge,
            (
                (prop.identifier, target)
                for held in iter(take, None)
                for prop in held.properties
                if isinstance(prop, bpy.types.PointerProperty | bpy.types.CollectionProperty)
                for target in option.of_optional(prop.fixed_type).to_list()
            ),
        )
    )
