"""Preset catalogs, shared catalog invalidation, and capture and application of scoped settings."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, nullcontext
from enum import Enum
from functools import cached_property, partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, TYPE_CHECKING

from bl_operators.presets import AddPresetBase
import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.stores import removed
from rasm.records.trees import Owner

from ...commands.invocations import Open, Popup, Save
from ...commands.operators import Answer, answered, Call, Command, Done, Empty, Invoke, Operator, Unchanged
from ...commands.placements import Placement
from ...data.lifecycle.acquisitions import Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Resource
from ...data.rna.conditions import Scoped
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.paths import is_collection, Native, rna, rna_definition, RnaPath, rooted, Struct, struct_at
from ...data.rna.snapshots import Applied, Snapshot
from ...errors import HostReason
from ...settings.presets import Preset, PRESET_PATH
from .rows import ConditionalRow, Keywords, operator_button, OperatorButton, realized, RowDraw

if TYPE_CHECKING:
    from bpy.stub_internal.rna_enums import IconItems, OperatorTypeFlagItems

# --- [TYPES] ----------------------------------------------------------------------------

type CatalogEntry[T] = tuple[str, T | Path, Outcome[T]]


class StoreCommand(Enum):
    """Store or preset command with the icon its buttons share and the undo step of its runs."""

    RESET = ("LOOP_BACK", ("UNDO",))
    COPY = ("COPYDOWN", ())
    PASTE = ("PASTEDOWN", ("UNDO",))
    RESTORE = ("RECOVER_LAST", ("UNDO",))
    FORGET = ("X", ("UNDO",))
    LOCK = ("LOCKED", ("UNDO",))
    APPLY = ("PRESET", ("UNDO",))
    STEP = ("FORWARD", ("UNDO",))
    SAVE = ("ADD", ())
    DELETE = ("X", ())
    IMPORT = ("IMPORT", ())
    EXPORT = ("EXPORT", ())
    REPLACE = ("FILE_REFRESH", ())
    RENAME = ("GREASEPENCIL", ())

    def __init__(self, icon: "IconItems", options: "tuple[OperatorTypeFlagItems, ...]") -> None:
        """Holds the command's icon and native operator options."""
        self.icon, self.options = icon, frozenset(options)

    def command[T: bpy.types.PropertyGroup](
        self,
        stem: Key,
        form: type[T],
        run: Callable[[Call[T]], Outcome[Answer]],
        invoke: Option[Invoke[T]] = NOTHING,
        seed: Option[Callable[[T, bpy.types.Event, Identity], Mapping[str, Value]]] = NOTHING,
    ) -> Operator[T]:
        """Builds the internal operator over a store or preset stem under the command's undo step."""
        return Operator(icon=Some(self.icon), options=frozenset((*self.options, "INTERNAL")), form=form, run=run, invoke=invoke, seed=seed, named=Some(f"{self.name.lower()}_{stem}"))


# --- [CONSTANTS] ------------------------------------------------------------------------

NAME: Final = AddPresetBase.__annotations__["name"]
CATALOGS: Final = Resource[dict[Key, object]](made=lambda _: nullcontext({}), renewed=Some(lambda _: {}))

# --- [MODELS] ---------------------------------------------------------------------------

# --- [FORMS]


class Offset(bpy.types.PropertyGroup):
    """Signed step a restore, forget, or preset step button names."""

    offset: Annotated[int, bpy.props.IntProperty(name="Offset", description="Signed step count", options={"HIDDEN"})]


class Named(bpy.types.PropertyGroup):
    """Preset an apply, delete, export, replace, or rename button names."""

    stem: Annotated[str, bpy.props.StringProperty(name="Preset", description="Preset file stem", options={"HIDDEN"})]


class Renamed(Named):
    """Saved preset and its new name."""

    name: NAME


class Saved(bpy.types.PropertyGroup):
    """Name entered in the save-preset dialog."""

    name: NAME


# --- [PRESETS]


class Listing[T: msgspec.Struct](ConditionalRow, frozen=True, kw_only=True, dict=True):
    """Preset catalog caching decoded preset entries in memory so `draw()` performs zero disk ops and zero `Snapshot.capture`."""

    # --- [STATE]

    preset: Preset[T]
    current: Callable[[bpy.types.Context], Outcome[T]]
    matches: Callable[[bpy.types.Context, tuple[T, ...]], Outcome[tuple[bool, ...]]]
    applied: Callable[[bpy.types.Context, T], Outcome[Answer]]

    @property
    def key(self) -> Key:
        """Listing menu key an `Opens` row opens."""
        return menu_key(self.preset)

    @cached_property
    def _catalog_cache(self) -> dict[str, tuple[object, tuple[CatalogEntry[T], ...]]]:
        """Decoded catalog per extension and revision."""
        return {}

    def catalog(self, identity: Identity) -> tuple[CatalogEntry[T], ...]:
        """Returns the in-memory cached preset catalog coherent across `Store`, `PresetMenu`, and `PresetGallery`."""
        current = CATALOGS.get(identity).bind(lambda revisions: option.of_optional(revisions.get(self.preset.key)))
        cached = option.of_optional(self._catalog_cache.get(identity.package))
        return cached.filter(lambda entry: current.to_optional() is entry[0]).map(lambda entry: entry[1]).default_with(lambda: self.refresh(identity))

    def refresh(self, identity: Identity) -> tuple[CatalogEntry[T], ...]:
        """Rebuilds the in-memory preset catalog from stat-cached `Preset.listed` / `Preset.read` under the shared revision."""
        entries = tuple((stem, kept, self.preset.read(kept)) for stem, kept in self.preset.listed(identity).items())
        match CATALOGS.get(identity):
            case Some(revisions):
                self._catalog_cache[identity.package] = (revisions.setdefault(self.preset.key, object()), entries)
            case Nothing():
                pass
        return entries

    def invalidate(self, identity: Identity) -> None:
        """Invalidates all copies of this catalog in the extension's registration."""
        match CATALOGS.get(identity):
            case Some(revisions):
                revisions.pop(self.preset.key, None)
            case Nothing():
                pass
        self._catalog_cache.pop(identity.package, None)

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> Mapping[StoreCommand, Command]:
        """StoreCommand operators over the preset stem."""
        stem = self.preset.key

        def json(_properties: object) -> tuple[str, *tuple[str, ...]]:
            return (".json",)

        def renaming(properties: Renamed, _event: bpy.types.Event, _identity: Identity) -> Mapping[str, Value]:
            return {"name": stem_label(properties.stem)}

        return MappingProxyType({
            StoreCommand.APPLY: StoreCommand.APPLY.command(stem, Named, self.apply_preset),
            StoreCommand.STEP: StoreCommand.STEP.command(stem, Offset, self.step_preset),
            StoreCommand.SAVE: StoreCommand.SAVE.command(stem, Saved, self.save_preset, Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog)))),
            StoreCommand.DELETE: StoreCommand.DELETE.command(
                stem, Named, self.delete_preset, Some(Popup[Named](partial(bpy.types.WindowManager.invoke_confirm, confirm_text="Remove", icon="WARNING"), message=Some(partial(asked, "Remove {}"))))
            ),
            StoreCommand.IMPORT: StoreCommand.IMPORT.command(stem, Empty, self.import_presets, Some(Open[Empty](extensions=json))),
            StoreCommand.EXPORT: StoreCommand.EXPORT.command(stem, Named, self.export_preset, Some(Save[Named](extensions=json))),
            StoreCommand.REPLACE: StoreCommand.REPLACE.command(
                stem,
                Named,
                self.replace_preset,
                Some(Popup[Named](partial(bpy.types.WindowManager.invoke_confirm, confirm_text="Replace"), message=Some(partial(asked, "Replace preset {} with current values?")))),
            ),
            StoreCommand.RENAME: StoreCommand.RENAME.command(stem, Renamed, self.rename_preset, Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))), Some(renaming)),
        })

    def apply_preset(self, call: Call[Named]) -> Outcome[Answer]:
        """Applies the preset."""
        return self.preset.loaded(call.identity, call.properties.stem).bind(partial(self.applied, call.context))

    def step_preset(self, call: Call[Offset]) -> Outcome[Answer]:
        """Applies the preset the offset places from the first one the current values match."""
        step = call.properties.offset
        values = tuple(value for _, _, value in self.refresh(call.identity))

        def stepped(stored: tuple[T, ...], marks: tuple[bool, ...]) -> Outcome[Answer]:
            return self.applied(call.context, stored[next(((index + step) % len(stored) for index, matched in enumerate(marks) if matched), 0 if step > 0 else -1)])

        return (
            joined(stepped, accumulated(values), self.matches(call.context, tuple(held for value in values for held in value.to_option().to_list()))) if values else Ok(Unchanged(reason="No presets"))
        )

    def changed(self, identity: Identity, result: Outcome[Answer], /) -> Outcome[Answer]:
        """Invalidates the catalog after a write, including a partially completed batch."""
        self.invalidate(identity)
        return result

    def save_preset(self, call: Call[Saved]) -> Outcome[Answer]:
        """Saves the current values as a preset, invalidating the cached catalog."""
        name, identity = call.properties.name, call.identity

        match claimed(self.preset, identity, name).to_optional():
            case (_, Path() as path) if self.preset.owned(identity, path):
                written = self.current(call.context).bind(partial(self.preset.written, path))
                return self.changed(identity, written.map(lambda _: Done(notes=(("INFO", reported("Replaced {}", path.stem)),))))
            case (_, _):
                return Error(Fault.of(HostReason.TAKEN, name, member=self.preset.folder(identity)))
            case None:
                saved = self.current(call.context).bind(partial(self.preset.saved, identity, name))
                return self.changed(identity, saved.map(lambda path: Done(notes=(("INFO", reported("Added {}", path.stem)),))))

    def delete_preset(self, call: Call[Named]) -> Outcome[Answer]:
        """Deletes the preset file and invalidates the cached catalog."""
        return self.changed(call.identity, user_preset(self.preset, call.identity, call.properties.stem).bind(removed).map(lambda _: Done()))

    def import_presets(self, call: Call[Empty]) -> Outcome[Answer]:
        """Copies files into saved presets and invalidates the cached catalog."""
        imported = accumulated(self.preset.imported(call.identity, path) for path in call.paths)
        return self.changed(call.identity, imported.map(lambda paths: Done(notes=tuple(("INFO", reported("Added {}", path.stem)) for path in paths))))

    def export_preset(self, call: Call[Named]) -> Outcome[Answer]:
        """Writes the preset to files."""
        return accumulated(self.preset.found(call.identity, call.properties.stem).bind(lambda stored: self.preset.exported(stored, path)) for path in call.paths).map(Done.wrote)

    def replace_preset(self, call: Call[Named]) -> Outcome[Answer]:
        """Replaces the saved preset with the current values and invalidates the cached catalog."""
        return self.changed(call.identity, joined(self.preset.written, user_preset(self.preset, call.identity, call.properties.stem), self.current(call.context)).map(lambda _: Done()))

    def rename_preset(self, call: Call[Renamed]) -> Outcome[Answer]:
        """Renames the saved preset file and invalidates the cached catalog."""
        identity, name, stem = call.identity, call.properties.name, call.properties.stem
        free = Ok(name).filter_with(
            lambda held: claimed(self.preset, identity, held).filter(lambda pair: pair[0] != stem).is_none(), partial(Fault.of, HostReason.TAKEN, name, member=self.preset.folder(identity))
        )

        return self.changed(identity, joined(self.preset.renamed, user_preset(self.preset, identity, stem), free).map(lambda _: Done()))

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Warms the preset catalog cache once and realizes footer buttons."""
        self.refresh(identity)
        commands = self.commands
        footer = (*steps(commands[StoreCommand.STEP], -1, {"text": ""}), *(OperatorButton(target=commands[command], keywords={"text": ""}) for command in (StoreCommand.SAVE, StoreCommand.IMPORT)))
        return realized(footer, identity).map(lambda buttons: partial(self.shown, identity, buttons))

    def shown(self, identity: Identity, footer: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws one apply button per cached preset without touching the filesystem during `draw()`."""
        commands = self.commands
        catalog = self.catalog(identity)
        valid = tuple((stem, held) for stem, _, value in catalog for held in value.to_option().to_list())
        matched = identity.telemetry.settled(self.matches(context, tuple(value for _, value in valid))).map(lambda marks: dict(zip((stem for stem, _ in valid), marks))).default_value({})

        def drawn_preset(entry: CatalogEntry[T]) -> None:
            stem, kept, value = entry
            line, chosen, user, name = layout.row(align=True), {"stem": stem}, self.preset.owned(identity, kept), Preset.titled(stem, kept)
            match identity.telemetry.settled(value):
                case Some():
                    caption: Keywords = {"text": name, "translate": False, "icon": "CHECKMARK" if matched.get(stem, False) else "BLANK1"}
                    identity.telemetry.faulted(operator_button(line, identity, Placement(commands[StoreCommand.APPLY], chosen), caption))
                case _:
                    line.label(text=name, translate=False, icon="ERROR")
            files = (StoreCommand.REPLACE, StoreCommand.RENAME, StoreCommand.EXPORT, StoreCommand.DELETE) if user else (StoreCommand.EXPORT,)
            seq.iter(lambda command: identity.telemetry.faulted(operator_button(line, identity, Placement(commands[command], chosen), {"text": "", "icon": command.icon})))(files)

        seq.iter(drawn_preset)(catalog)
        layout.separator()
        footer(layout.row(align=True), holder, context)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires the preset path, commands, `load_post` invalidation, and unregister cleanup."""

        @contextmanager
        def cache_scope() -> Generator[Outcome[None]]:
            try:
                yield Ok(None)
            finally:
                self._catalog_cache.pop(identity.package, None)

        return (PRESET_PATH, CATALOGS, (Tier.RESOURCES, cache_scope()), *self.commands.values())


class Captured(msgspec.Struct, frozen=True, kw_only=True):
    """Preset catalog of selected settings captured from the context owner and applied across a scope."""

    preset: Preset[Snapshot]
    scope: Scoped
    selection: tuple[RnaPath, ...]

    @property
    def key(self) -> Key:
        """Menu key shared with the preset listing."""
        return menu_key(self.preset)

    def listing(self) -> Outcome[Listing[Snapshot]]:
        """Resolves the selected settings once into the listing over the scope's context owner."""
        return accumulated(Descriptor.resolve(self.scope.owner_type, path, bpy.types.Property) for path in self.selection).map(
            lambda selected: Listing(preset=self.preset, current=partial(self.current, selected), matches=self.matching, applied=self.spread)
        )

    def current(self, selected: tuple[Descriptor, ...], context: bpy.types.Context) -> Outcome[Snapshot]:
        """Selected settings of the context owner (called only on save/replace)."""
        return rooted(self.scope.owner_type, context).bind(lambda owner: Snapshot.capture(owner, Some(selected)))

    def matching(self, context: bpy.types.Context, stored: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
        """Tests whether each stored preset matches the context owner using direct `Descriptor.read` + `Descriptor.equal` (zero `Snapshot.capture`)."""
        return rooted(self.scope.owner_type, context).bind(lambda owner: accumulated(snapshot_matches(owner, value) for value in stored))

    def spread(self, context: bpy.types.Context, stored: Snapshot) -> Outcome[Answer]:
        """Applies a preset over every owner of the scope, an absent fault per member a preset holds and no owner takes."""
        owner = self.scope.owner_type.__name__

        def finished(outcomes: tuple[Applied, ...]) -> Outcome[Answer]:
            match outcomes:
                case ():
                    return Ok(Unchanged(reason=bpy.app.translations.pgettext_rpt("No {} in scope").format(owner)))
                case _:
                    absent = (Applied(outcome=Error(Fault.of(Reason.ABSENT, owner, member=rna(path)))) for path in dict.fromkeys(path for outcome in outcomes for path in outcome.skipped))
                    return answered(Applied.join((*outcomes, *absent)), "Settings hold preset")

        return self.scope.owners(context).map(lambda owners: tuple(map(stored.apply, owners))).bind(finished)


# --- [OPERATIONS] -----------------------------------------------------------------------


def snapshot_matches(root: Native, snapshot: Snapshot, locked: frozenset[RnaPath] = frozenset()) -> Outcome[bool]:
    """Tests whether every unlocked member and collection length in `snapshot` matches `root` via `Descriptor.read` + `Descriptor.equal`."""
    identifier = rna_definition(root).identifier

    def within(path: RnaPath) -> bool:
        return any(path[: len(prefix)] == prefix for prefix in locked)

    def collection_matches(owner_path: RnaPath, held: Owner[Value, RnaPath, RnaPath]) -> bool:
        match struct_at(root, owner_path):
            case Some(live) if is_collection(live):
                return len(live) == len(held.children)
            case Some():
                return True
            case _:
                return False

    def row_matches(owner_path: RnaPath, member_path: RnaPath, desired: Value) -> bool:
        full_path = (*owner_path, *member_path)
        return within(full_path) or Descriptor.located(root, full_path).to_option().map(lambda found: found[1].equal(found[1].read(found[0]), desired)).default_value(value=False)

    return (
        Ok(
            all(
                collection_matches(owner_path, held) and all(row_matches(owner_path, member_path, value) for member_path, value in held.rows)
                for owner_path, held in snapshot.tree.owners.items()
                if not within(owner_path)
            )
        )
        if snapshot.struct == identifier
        else Error(Fault.of(Reason.OUTSIDE, root, snapshot.struct, member=identifier))
    )


def menu_key[T: msgspec.Struct](preset: Preset[T], /) -> Key:
    """Key of the menu listing a preset's catalog."""
    return f"{preset.key}_presets"


def stem_label(stem: str, /) -> str:
    """User preset stem formatted as space-separated text preserving capitalization and acronyms."""
    return stem.replace("_", " ")


def reported(template: str, stem: str, translate: Callable[[str], str] = bpy.app.translations.pgettext_rpt) -> str:
    """Translated template over a preset's typed name."""
    return translate(template).format(stem_label(stem))


def steps(command: Command, back: int, keywords: Keywords = MappingProxyType({})) -> tuple[OperatorButton, ...]:
    """Step buttons over a command's signed offset, the one moving back first."""
    return tuple(OperatorButton(target=Placement(command, {"offset": offset}), keywords=keywords, icon=Some("BACK" if offset == back else "FORWARD")) for offset in (back, -back))


def asked(template: str, _context: bpy.types.Context, properties: Named, /) -> Outcome[str]:
    """Confirmation text of a translated template over the preset's typed name."""
    return Ok(reported(template, properties.stem, bpy.app.translations.pgettext_iface))


# --- [FILES]


def claimed[T: msgspec.Struct](preset: Preset[T], identity: Identity, name: str) -> Option[tuple[str, T | Path]]:
    """Returns the listed preset whose file name the name takes, compared case-folded."""
    normalized = Preset.stem_of(name).casefold()
    return option.of_optional(next((pair for pair in preset.listed(identity).items() if pair[0].casefold() == normalized), None))


def user_preset[T: msgspec.Struct](preset: Preset[T], identity: Identity, stem: str) -> Outcome[Path]:
    """Returns the user file of a stem, absent fault for a stock preset."""
    return preset.found(identity, stem).bind(
        lambda stored: option.of_optional(try_downcast(Path, stored)).filter(partial(preset.owned, identity)).to_result_with(partial(Fault.of, Reason.ABSENT, preset.folder(identity), member=stem))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CATALOGS", "Captured", "Listing", "Offset", "StoreCommand", "menu_key", "snapshot_matches", "steps"]
