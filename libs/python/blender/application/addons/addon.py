"""The enabled add-on: its manifest, folders, log, main-loop work and the names Blender registers for it."""

from base64 import b32encode
from collections.abc import Mapping
from functools import partial
from importlib.resources import files
from inspect import getfile
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Final
from uuid import NAMESPACE_URL, uuid5

import bpy
from expression import Error, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.addons.lifecycle.logs import Log
from rasm.addons.lifecycle.scheduler import Scheduler
from rasm.addons.registration.lifetimes import EventListeners
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.rna.structs import BpyStruct, struct_at
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

FORMS: Final[Mapping[type[BpyStruct], str]] = MappingProxyType({
    **{
        base: f"{{ID}}_{infix}_{{key}}"
        for base, infix in (
            (bpy.types.Panel, "PT"),
            (bpy.types.Menu, "MT"),
            (bpy.types.Header, "HT"),
            (bpy.types.UIList, "UL"),
            (bpy.types.AssetShelf, "AST"),
            (bpy.types.FileHandler, "FH"),
            (bpy.types.GizmoGroup, "GGT"),
            (bpy.types.Gizmo, "GT"),
        )
    },
    **dict.fromkeys((bpy.types.NodeTree, bpy.types.Node, bpy.types.NodeSocket, bpy.types.NodeTreeInterfaceSocket, bpy.types.KeyingSetInfo, bpy.types.USDHook), "{ID}_{BASE}_{key}"),
    bpy.types.Operator: "{ID}.{key}",
    **dict.fromkeys((bpy.types.PropertyGroup, bpy.types.RenderEngine), "{ID}_{key}"),
})

# --- [TYPES] ----------------------------------------------------------------------------


class Manifest(msgspec.Struct, frozen=True, kw_only=True):
    """`blender_manifest.toml` fields read."""

    id: str
    name: str
    version: str

    @property
    def prefix(self) -> str:
        """Prefix of every property, record, and command identifier the extension declares."""
        return property_identifier(self.id, "")

    @property
    def stamp(self) -> Mapping[str, str]:
        """File metadata naming the extension and its version as the software that wrote the file."""
        return {"Software": f"{self.name} {self.version}"}


class Addon(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Enabled add-on every callback runs under, with its manifest, user folder, log and scheduler."""

    package: str
    manifest: Manifest
    folder: Path
    log: Log
    scheduler: Scheduler
    listeners: EventListeners = msgspec.field(default_factory=EventListeners)

    @classmethod
    def read(cls, package: str, /, *, log: type[Log] = Log) -> Outcome["Addon"]:
        """Read the extension manifest and prepare its user folder, leaving the log and scheduler closed."""
        try:
            manifest: Outcome[Manifest] = Ok(msgspec.toml.decode((files(package) / "blender_manifest.toml").read_bytes(), type=Manifest))
        except (ImportError, OSError, msgspec.DecodeError) as error:
            manifest = Error(Fault.of(Reason.UNREADABLE, package, error, member="blender_manifest.toml"))
        folder = (
            catch(bpy.utils.extension_path_user, exception=ValueError)(package, create=True)
            .map_error(partial(Fault.of, BlenderReason.UNREGISTERED, package))
            .filter(bool, Fault.of(Reason.UNWRITABLE, package, "host created no user folder"))
            .map(Path)
        )

        def built(held: Manifest, directory: Path) -> "Addon":
            listeners = EventListeners()
            entries = log(package, directory, service=held.id, version=held.version, listeners=listeners)
            return cls(package=package, manifest=held, folder=directory, log=entries, scheduler=Scheduler(entries.record, listeners), listeners=listeners)

        return combined(manifest, folder).map(built)

    @property
    def installed(self) -> Path:
        """Folder the extension is installed in."""
        return Path(getfile(sys.modules[self.package])).parent

    def name(self, base: type[BpyStruct], key: Identifier, /) -> str:
        """Return the name Blender registers a class of this base under for a key, a digest standing for a key that makes it longer than Blender takes."""
        operator, engine = base is bpy.types.Operator, base is bpy.types.RenderEngine
        scope = self.manifest.id.lower() if operator else self.manifest.id.upper()
        form = partial(FORMS[base].format, BASE=base.__name__)
        limit = 31 if engine else 60 if operator else 63
        stated = form(ID=scope, key=key.upper() if engine else key)
        if len(stated.encode()) <= limit:
            return stated
        digest = b32encode(uuid5(NAMESPACE_URL, f"{self.manifest.id}/{key}").bytes).decode().rstrip("=")
        short = f"_{digest.lower()}" if operator else digest
        return form(ID=scope[: limit - len(form(ID="", key=short))], key=short)

    def identifier(self, key: Identifier, /) -> str:
        """Return the property, record or command identifier for a key, opening with the extension's ID."""
        return property_identifier(self.manifest.id, key)

    def owns(self, identifier: str, /) -> bool:
        """Whether an identifier is a property, record or command the extension declares."""
        return identifier.startswith(self.manifest.prefix)

    def preferences[T: bpy.types.AddonPreferences](self, kind: type[T], /) -> Option[T]:
        """Return the extension's preferences as a class, `bpy.types.AddonPreferences` for any, and Nothing while they are of another or none is registered."""
        return option.of_optional(bpy.context.preferences).bind(lambda held: struct_at(held, f'addons["{self.package}"].preferences', kind))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Addon"]
