"""Value stores over attached form groups and cached preset catalogs avoiding 60Hz disk, snapshot, and MsgPack overhead in draw()."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
import datetime
from enum import Enum
from functools import cached_property, partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, Generic, TYPE_CHECKING, TypeVar

from bl_operators.presets import AddPresetBase
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import msgspec

from rasm.records import accumulated, combined, Fault, joined, Outcome, Owner, paired, Reason, removed, Retention

from ...commands.invocations import Open, Popup, Save
from ...commands.operators import Answer, answered, Call, Command, Done, Empty, Invoke, Operator, Placement, Unchanged
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, Tier, UnitHandler
from ...data.rna.conditions import Scoped
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.paths import is_collection, Native, rna, rna_definition, RnaPath, rooted, Struct, struct_at
from ...data.rna.properties import annotated
from ...data.rna.snapshots import Applied, Snapshot
from ...errors import HostReason
from ...settings.attachments import Attached, Attachment, Host
from ...settings.presets import Preset, PRESET_PATH
from .members import Member
from .rows import ConditionalRow, Keywords, operator_button, OperatorButton, realized, RowContent, RowDraw

if TYPE_CHECKING:
    from bpy.stub_internal.rna_enums import IconItems, OperatorTypeFlagItems

# --- [TYPES] ----------------------------------------------------------------------------

type Replacement = Callable[[Member], RowContent]
type CatalogEntry[T] = tuple[str, T | Path, Outcome[T]]
T_co = TypeVar("T_co", bound=bpy.types.PropertyGroup, covariant=True, default=bpy.types.PropertyGroup)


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
CATALOG_REVISION: Final[dict[tuple[Key, str], int]] = {}
CATALOG_SEQ: Final[list[int]] = [0]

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


class Lock(bpy.types.PropertyGroup):
    """Member a lock button names, each store declaring the enum of its own form members in a subclass."""

    field: str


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
    def _catalog_cache(self) -> dict[str, tuple[int, tuple[CatalogEntry[T], ...]]]:
        """Typed per-package catalog entries validated against the shared `(preset.key, package)` revision table."""
        return {}

    def catalog(self, identity: Identity) -> tuple[CatalogEntry[T], ...]:
        """Returns the in-memory cached preset catalog coherent across `Store`, `PresetMenu`, and `PresetGallery`."""
        cache_key = (self.preset.key, identity.package)
        current = CATALOG_REVISION.get(cache_key)
        cached = self._catalog_cache.get(identity.package)
        if current is not None and cached is not None and cached[0] == current:
            return cached[1]
        return self.refresh(identity)

    def refresh(self, identity: Identity) -> tuple[CatalogEntry[T], ...]:
        """Rebuilds the in-memory preset catalog from stat-cached `Preset.listed` / `Preset.read` under the shared revision."""
        cache_key = (self.preset.key, identity.package)
        revision = CATALOG_REVISION.setdefault(cache_key, next_catalog_revision())
        entries = tuple((stem, kept, self.preset.read(kept)) for stem, kept in self.preset.listed(identity).items())
        self._catalog_cache[identity.package] = (revision, entries)
        return entries

    def invalidate(self, identity: Option[Identity] = NOTHING) -> None:
        """Clears shared and local cached catalog entries for one extension or all extensions sharing this preset key."""
        match identity:
            case Some(held):
                CATALOG_REVISION.pop((self.preset.key, held.package), None)
                self._catalog_cache.pop(held.package, None)
            case _:
                stale = tuple(key for key in CATALOG_REVISION if key[0] == self.preset.key)

                def drop(key: tuple[Key, str]) -> None:
                    CATALOG_REVISION.pop(key, None)

                seq.iter(drop)(stale)
                self._catalog_cache.clear()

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

    def save_preset(self, call: Call[Saved]) -> Outcome[Answer]:
        """Saves the current values as a preset, invalidating the cached catalog."""
        name, identity = call.properties.name, call.identity

        def finish(answer: Answer) -> Answer:
            self.invalidate(Some(identity))
            return answer

        match claimed(self.preset, identity, name).to_optional():
            case (_, Path() as path) if self.preset.owned(identity, path):
                return self.current(call.context).bind(partial(self.preset.written, path)).map(lambda _: finish(Done(notes=(("INFO", reported("Replaced {}", path.stem)),))))
            case (_, _):
                return Error(Fault.of(HostReason.TAKEN, name, member=self.preset.folder(identity)))
            case None:
                return self.current(call.context).bind(partial(self.preset.saved, identity, name)).map(lambda path: finish(Done(notes=(("INFO", reported("Added {}", path.stem)),))))

    def delete_preset(self, call: Call[Named]) -> Outcome[Answer]:
        """Deletes the preset file and invalidates the cached catalog."""

        def finish(_: object) -> Answer:
            self.invalidate(Some(call.identity))
            return Done()

        return user_preset(self.preset, call.identity, call.properties.stem).bind(removed).map(finish)

    def import_presets(self, call: Call[Empty]) -> Outcome[Answer]:
        """Copies files into saved presets and invalidates the cached catalog."""

        def finish(paths: tuple[Path, ...]) -> Answer:
            self.invalidate(Some(call.identity))
            return Done(notes=tuple(("INFO", reported("Added {}", path.stem)) for path in paths))

        return accumulated(self.preset.imported(call.identity, path) for path in call.paths).map(finish)

    def export_preset(self, call: Call[Named]) -> Outcome[Answer]:
        """Writes the preset to files."""
        return accumulated(self.preset.found(call.identity, call.properties.stem).bind(lambda stored: self.preset.exported(stored, path)) for path in call.paths).map(Done.wrote)

    def replace_preset(self, call: Call[Named]) -> Outcome[Answer]:
        """Replaces the saved preset with the current values and invalidates the cached catalog."""

        def finish(_: object) -> Answer:
            self.invalidate(Some(call.identity))
            return Done()

        return joined(self.preset.written, user_preset(self.preset, call.identity, call.properties.stem), self.current(call.context)).map(finish)

    def rename_preset(self, call: Call[Renamed]) -> Outcome[Answer]:
        """Renames the saved preset file and invalidates the cached catalog."""
        identity, name, stem = call.identity, call.properties.name, call.properties.stem
        free = Ok(name).filter_with(
            lambda held: claimed(self.preset, identity, held).filter(lambda pair: pair[0] != stem).is_none(), partial(Fault.of, HostReason.TAKEN, name, member=self.preset.folder(identity))
        )

        def finish(_: object) -> Answer:
            self.invalidate(Some(identity))
            return Done()

        return joined(self.preset.renamed, user_preset(self.preset, identity, stem), free).map(finish)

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

        def cleared() -> Outcome[None]:
            self.invalidate(Some(identity))
            return Ok(None)

        @contextmanager
        def cache_scope() -> Generator[Outcome[None]]:
            try:
                yield Ok(None)
            finally:
                self.invalidate(Some(identity))

        return (PRESET_PATH, (Tier.RESOURCES, cache_scope()), *self.commands.values(), UnitHandler(handlers=bpy.app.handlers.load_post, body=cleared))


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
            lambda selected: Listing(preset=self.preset, current=partial(self.current, selected), matches=partial(self.matching, selected), applied=self.spread)
        )

    def current(self, selected: tuple[Descriptor, ...], context: bpy.types.Context) -> Outcome[Snapshot]:
        """Selected settings of the context owner (called only on save/replace)."""
        return rooted(self.scope.owner_type, context).bind(lambda owner: Snapshot.capture(owner, Some(selected)))

    def matching(self, _selected: tuple[Descriptor, ...], context: bpy.types.Context, stored: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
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


# --- [STORES]


class Store(ConditionalRow, Generic[T_co], frozen=True, kw_only=True, dict=True):  # ruff: ignore[non-pep695-generic-class]
    """Value sets of an attached form group held as cached snapshots, drawn as the values popover with zero 60Hz `Snapshot.capture`."""

    # --- [STATE]

    attachment: Attachment[T_co]
    host: Option[Member] = NOTHING
    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING
    presets: Option[Preset[Snapshot]] = NOTHING
    scope: Option[Scoped[Host]] = NOTHING
    fields: Mapping[str, Replacement] = MappingProxyType({})

    @property
    def panel(self) -> Key:
        """Key of the values popover."""
        return f"{self.attachment.key}_values"

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachment the store binds."""
        return (self.attachment,)

    def listing(self, identity: Identity) -> Outcome[Option[Listing[Snapshot]]]:
        """Preset catalog over the host the context pointer names, matching presets directly via `Descriptor.read` + `Descriptor.equal`."""

        def match_presets(attached: Attached[T_co], context: bpy.types.Context, values: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
            def checked(host: Host) -> Outcome[tuple[bool, ...]]:
                group = attached.struct(host)
                return attached.locks(host).bind(lambda locks: accumulated(snapshot_matches(group, value, frozenset((key,) for key in locks) | preset_skipped_paths(group)) for value in values))

            return hosted(attached, context).bind(checked)

        return self.attachment.bound(identity).map(
            lambda attached: self.presets.map(
                lambda preset: Listing(
                    preset=preset,
                    current=lambda context: hosted(attached, context).bind(attached.preset),
                    matches=partial(match_presets, attached),
                    applied=lambda context, value: self._recorded(identity, context, lambda held, host: held.applied(host, value).map(lambda wrote: Some(Done()).filter(lambda _: wrote))),
                )
            )
        )

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> Mapping[StoreCommand, Command]:
        """Command operators over the attachment key."""
        stem, form = self.attachment.key, self.attachment.form

        def locked() -> type[Lock]:
            field = bpy.props.EnumProperty(name="Member", description="Member to lock or unlock", items=tuple((name, name, "") for name in annotated(form)), options={"HIDDEN"})
            return type(f"{form.__name__}Lock", (Lock,), {"__annotations__": {"field": field}})

        locking = self.presets.map(lambda _: {StoreCommand.LOCK: StoreCommand.LOCK.command(stem, locked(), self.lock_value)}).default_value(dict[StoreCommand, Command]())
        return MappingProxyType({
            StoreCommand.RESET: StoreCommand.RESET.command(stem, Empty, self.reset_values),
            StoreCommand.COPY: StoreCommand.COPY.command(stem, Empty, self.copy_values),
            StoreCommand.PASTE: StoreCommand.PASTE.command(stem, Empty, self.paste_values),
            StoreCommand.RESTORE: StoreCommand.RESTORE.command(stem, Offset, self.restore_values),
            StoreCommand.FORGET: StoreCommand.FORGET.command(stem, Offset, self.forget_values),
            **locking,
        })

    def reset_values(self, call: Call[Empty]) -> Outcome[Answer]:
        """Unsets explicitly set editable form members and runs their updates."""
        inherited = bpy.types.PropertyGroup.bl_rna.properties

        def reset(attached: Attached[T_co], host: Host) -> Outcome[Option[Done]]:
            group = attached.struct(host)
            held = tuple(
                prop.identifier
                for prop in rna_definition(group).properties
                if prop.identifier not in inherited and not group.is_property_readonly(prop.identifier) and group.is_property_set(prop.identifier)
            )

            def unset(identifier: str) -> None:
                group.property_unset(identifier)
                group.path_resolve(identifier, False).update()  # ruff: ignore[boolean-positional-value-in-call]

            seq.iter(unset)(held)
            return Ok(Some(Done()) if held else NOTHING)

        return self._recorded(call.identity, call.context, reset)

    def copy_values(self, call: Call[Empty]) -> Outcome[Answer]:
        """Copies the values to the clipboard."""
        return combined(
            lambda snapshot, window_manager: snapshot.copied(window_manager),
            self._held(call.identity, call.context).bind(lambda held: Snapshot.capture(held[0].struct(held[1]))),
            rooted(bpy.types.WindowManager, call.context),
        ).map(lambda _: Done())

    def paste_values(self, call: Call[Empty]) -> Outcome[Answer]:
        """Pastes clipboard values over every scope owner, the host alone while no scope is stated."""
        context = call.context

        def pasted(attached: Attached[T_co], host: Host) -> Outcome[Option[Done]]:
            return joined(
                lambda owners, window_manager: Snapshot.pasted(window_manager, tuple(map(attached.struct, owners))),
                self.scope.map(lambda scope: scope.owners(context)).default_value(Ok((host,))),
                rooted(bpy.types.WindowManager, context),
            ).map(lambda outcomes: Some(Done()).filter(lambda _: any(outcome.written for outcome in outcomes)))

        return self._recorded(call.identity, context, pasted)

    def restore_values(self, call: Call[Offset]) -> Outcome[Answer]:
        """Restores the value set the offset names in history, older ones positive."""
        return joined(
            lambda held, kept: held[0].stepped(held[1], call.properties.offset, datetime.datetime.now(datetime.UTC), kept), self._held(call.identity, call.context), self._kept(call.identity)
        ).map(concluded)

    def forget_values(self, call: Call[Offset]) -> Outcome[Answer]:
        """Removes a value set from history."""
        return self._held(call.identity, call.context).bind(lambda held: held[0].forgotten(held[1], call.properties.offset)).map(concluded)

    def lock_value(self, call: Call[Lock]) -> Outcome[Answer]:
        """Keeps the member's value when presets apply."""
        return self._held(call.identity, call.context).bind(lambda held: held[0].toggled(held[1], call.properties.field)).map(lambda _: Done())

    # --- [STEPS]

    def _held(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Attached[T_co], Host]]:
        """Binds the attachment and reads the host the context pointer names."""
        return self.attachment.bound(identity).bind(lambda attached: hosted(attached, context).map(lambda host: (attached, host)))

    def _kept(self, identity: Identity) -> Outcome[Retention]:
        """History retention the store reads, the default while it states none."""
        return self.retention.map(lambda read: read(identity)).default_with(lambda: Ok(Retention()))

    def _recorded(self, identity: Identity, context: bpy.types.Context, write: Callable[[Attached[T_co], Host], Outcome[Option[Done]]]) -> Outcome[Answer]:
        """Runs an edit, adding the prior value set to history when it changes a value."""
        return joined(lambda held, kept: held[0].recorded(held[1], lambda: write(*held), datetime.datetime.now(datetime.UTC), kept), self._held(identity, context), self._kept(identity)).map(
            lambda change: change.default_value(Unchanged(reason="No value changed"))
        )

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the preset catalog, member locks, clipboard and history steps, and one restore and forget row per history entry."""
        commands = self.commands
        lines = accumulated(
            realized(buttons, identity)
            for buttons in (tuple(OperatorButton(target=commands[command]) for command in (StoreCommand.COPY, StoreCommand.PASTE)), steps(commands[StoreCommand.RESTORE], 1))
        )
        listing = self.listing(identity).bind(lambda found: found.map(lambda held: realized((held,), identity).map(Some)).default_value(Ok(NOTHING)))
        return combined(partial(partial, self.shown, identity), self.attachment.bound(identity), listing, lines)

    def shown(
        self,
        identity: Identity,
        attached: Attached[bpy.types.PropertyGroup],
        listing: Option[RowDraw],
        lines: tuple[RowDraw, ...],
        layout: bpy.types.UILayout,
        holder: Struct,
        context: bpy.types.Context,
    ) -> None:
        """Draws cached preset catalog, cached locks, clipboard/history buttons, and cached history entries without per-redraw MsgPack decode."""
        commands, found = self.commands, hosted(attached, context)
        seq.iter(lambda draw: draw(layout, holder, context))(listing.to_list())

        def drawn_locks(host: Host, lock: Command) -> None:
            kept, group, declared = attached.locks(host), attached.struct(host), annotated(attached.form)
            locks = identity.telemetry.settled(kept).default_value(frozenset())

            def drawn_lock(prop: bpy.types.Property) -> None:
                keywords: Keywords = {"text": prop.name, "text_ctxt": prop.translation_context, "icon": "LOCKED" if prop.identifier in locks else "UNLOCKED"}
                identity.telemetry.faulted(operator_button(layout, identity, Placement(lock, {"field": prop.identifier}), keywords))

            seq.iter(drawn_lock)(prop for prop in rna_definition(group).properties if prop.identifier in declared)

        seq.iter(lambda draw: draw())(partial(drawn_locks, host, lock) for host in found.to_option().to_list() if (lock := commands.get(StoreCommand.LOCK)) is not None)
        layout.separator()
        seq.iter(lambda draw: draw(layout.row(align=True), holder, context))(lines)
        entries = (
            identity.telemetry
            .settled(found.bind(attached.history))
            .map(lambda value: (*((index, entry.moment) for index, entry in enumerate(value.past, 1)), *((-index, entry.moment) for index, entry in enumerate(value.future, 1))))
            .default_value(())
        )

        def drawn_history(entry: tuple[int, datetime.datetime]) -> None:
            offset, moment = entry
            line, chosen = layout.row(align=True), {"offset": offset}
            identity.telemetry.faulted(
                paired(
                    operator_button(
                        line, identity, Placement(commands[StoreCommand.RESTORE], chosen), {"text": f"{moment.astimezone():%X}", "translate": False, "icon": "BACK" if offset > 0 else "FORWARD"}
                    ),
                    operator_button(line, identity, Placement(commands[StoreCommand.FORGET], chosen), {"text": "", "icon": "X"}),
                )
            )

        seq.iter(drawn_history)(entries)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires the command operators and the preset catalog over the bound attachment."""
        return self.listing(identity).map(lambda listing: (*self.commands.values(), *listing.to_list()))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MATCHING]


def next_catalog_revision() -> int:
    """Returns a strictly monotonic catalog revision token preventing post-unregister collisions."""
    CATALOG_SEQ[0] += 1
    return CATALOG_SEQ[0]


def non_null_count(items: Iterable[object], /) -> int:
    """Counts non-None elements in a live RNA collection without assuming every slot holds a struct."""
    return sum(1 for item in items if item is not None)


def snapshot_matches(root: Native, snapshot: Snapshot, locked: frozenset[RnaPath] = frozenset()) -> Outcome[bool]:
    """Tests whether every unlocked member and collection length in `snapshot` matches `root` via `Descriptor.read` + `Descriptor.equal`."""
    identifier = rna_definition(root).identifier
    if snapshot.struct != identifier:
        return Error(Fault.of(Reason.OUTSIDE, root, snapshot.struct, member=identifier))

    def within(path: RnaPath) -> bool:
        return any(path[: len(prefix)] == prefix for prefix in locked)

    def collection_matches(owner_path: RnaPath, held: Owner[Value, RnaPath, RnaPath]) -> bool:
        match struct_at(root, owner_path):
            case Some(live) if is_collection(live):
                return non_null_count(live) == len(held.children)
            case Some():
                return True
            case _:
                return False

    def row_matches(owner_path: RnaPath, member_path: RnaPath, desired: Value) -> bool:
        full_path = (*owner_path, *member_path)
        if locked and within(full_path):
            return True
        return Descriptor.located(root, full_path).to_option().map(lambda found: found[1].equal(found[1].read(found[0]), desired)).default_value(value=False)

    matched = all(
        collection_matches(owner_path, held) and all(row_matches(owner_path, member_path, value) for member_path, value in held.rows)
        for owner_path, held in snapshot.tree.owners.items()
        if not (locked and within(owner_path))
    )
    return Ok(matched)


def preset_skipped_paths(struct: Struct) -> frozenset[RnaPath]:
    """Returns paths skipped in presets (`is_skip_preset`) across nested property groups."""

    def paths(owner: Struct, prefix: RnaPath) -> Generator[RnaPath]:
        members = tuple((descriptor.prop, (*prefix, descriptor.prop.identifier)) for descriptor in Descriptor.saved(owner))
        yield from (slot for prop, slot in members if prop.is_skip_preset)
        yield from (
            nested
            for prop, slot in members
            if isinstance(prop, bpy.types.PointerProperty)
            for group in (getattr(owner, prop.identifier),)
            if isinstance(group, bpy.types.PropertyGroup)
            for nested in paths(group, slot)
        )

    return frozenset(paths(struct, ()))


# --- [NAMES]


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


# --- [HOSTS]


def hosted(attached: Attached[bpy.types.PropertyGroup], context: bpy.types.Context) -> Outcome[Host]:
    """Returns the host of the attachment's owner type a layout's context pointer names, absent fault when unset."""
    return option.of_optional(try_downcast(attached.owner, getattr(context, attached.name, None))).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=attached.name))


def concluded[V](change: Option[V]) -> Answer:
    """Done for a history move, unchanged past either end."""
    return change.map(lambda _: Done()).default_value(Unchanged(reason="No history entry at offset"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Captured", "Listing", "Replacement", "Store", "StoreCommand", "menu_key"]
