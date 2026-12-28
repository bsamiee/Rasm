"""Preset catalogs, shared catalog invalidation, and capture and application of scoped settings."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, nullcontext
from enum import Enum
from functools import cached_property, partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, TYPE_CHECKING, TypeIs

from bl_operators.presets import AddPresetBase
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import msgspec
from typing_extensions import TypeForm

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.file_browser import Open, Save
from rasm.addons.commands.operators import Command, Empty, Invoke, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, answered, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.registries import PresetPath
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.presets import Preset
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import EnumItem
from rasm.datablocks.rna.paths import rna, RnaPath
from rasm.datablocks.rna.structs import BpyStruct, context_member, is_collection, rna_definition, RnaOwner, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.buttons import operator_button, OperatorButton
from rasm.editors.layout.rows import ConditionalRow, Keywords, realized, RowDraw
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import remove_file
from rasm.records.trees import Node

if TYPE_CHECKING:
    from bpy.stub_internal.rna_enums import IconItems, OperatorTypeFlagItems

# --- [VALUES] ---------------------------------------------------------------------------

NAME: Final = AddPresetBase.__annotations__["name"]

# --- [TYPES] ----------------------------------------------------------------------------

type Catalog[T] = tuple[tuple[EnumItem, Outcome[T], bool], ...]
type CatalogState[T] = tuple[TypeForm[T], Callable[[], Catalog[T]], Catalog[T]]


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
        stem: Identifier,
        form: type[T],
        run: Callable[[Call[T]], Outcome[Answer]],
        invoke: Option[Invoke[T]] = NOTHING,
        seed: Option[Callable[[T, bpy.types.Event, Identity], Mapping[str, Value]]] = NOTHING,
    ) -> Operator[T]:
        """Builds the internal operator over a store or preset stem under the command's undo step."""
        return Operator(icon=Some(self.icon), options=frozenset((*self.options, "INTERNAL")), form=form, run=run, invoke=invoke, seed=seed, named=Some(f"{self.name.lower()}_{stem}"))


class Offset(bpy.types.PropertyGroup):
    """Signed step a restore, forget, or preset step button names."""

    offset: Annotated[int, bpy.props.IntProperty(name="Offset", description="Signed step count", options={"HIDDEN"})]


class PresetChoice(bpy.types.PropertyGroup):
    """Preset an apply, delete, export, replace, or rename button names."""

    stem: Annotated[str, bpy.props.StringProperty(name="Preset", description="Preset file stem", options={"HIDDEN"})]


class PresetRename(PresetChoice):
    """Saved preset and its new name."""

    name: NAME


class PresetSave(bpy.types.PropertyGroup):
    """Name entered in the save-preset dialog."""

    name: NAME


class Listing[T: msgspec.Struct](ConditionalRow, frozen=True, kw_only=True, dict=True):
    """Preset catalog caching decoded preset entries in memory so `draw()` performs zero disk ops and zero `Snapshot.capture`."""

    preset: Preset[T]
    current: Callable[[bpy.types.Context], Outcome[T]]
    matches: Callable[[bpy.types.Context, tuple[T, ...]], Outcome[tuple[bool, ...]]]
    applied: Callable[[bpy.types.Context, T], Outcome[Answer]]

    @property
    def key(self) -> Identifier:
        """Listing menu key an `Opens` row opens."""
        return menu_key(self.preset)

    # --- [CATALOG]

    @property
    def _catalog_key(self) -> tuple[Identifier, object]:
        return self.preset.key, self.preset.decoder.type

    def catalog(self, identity: Identity) -> Catalog[T]:
        """Reads immutable entries by preset namespace and decoder type."""
        match CATALOGS.get(identity).bind(lambda held: option.of_optional(held.get(self._catalog_key))):
            case Some(entry) if catalog_for(entry, self.preset.decoder.type):
                return entry[2]
            case _:
                return ()

    def refresh(self, identity: Identity) -> Catalog[T]:
        """Replaces a shared catalog after writes or an external refresh request."""

        def read() -> Catalog[T]:
            sources = self.preset.listed(identity)
            return tuple((entry, self.preset.read(source), self.preset.owned(identity, source)) for entry in self.preset.entries(sources) if (source := sources.get(entry[0])) is not None)

        entries = read()
        seq.iter(lambda held: held.update({self._catalog_key: (self.preset.decoder.type, read, entries)}))(CATALOGS.get(identity).to_list())
        return entries

    @contextmanager
    def catalog_scope(self, identity: Identity) -> Generator[Outcome[None]]:
        """Prepares the catalog after Blender opens the preset paths."""
        if self._catalog_key not in CATALOGS[identity]:
            self.refresh(identity)
        yield Ok(None)

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> Mapping[StoreCommand, Command]:
        """StoreCommand operators over the preset stem."""
        stem = self.preset.key

        def json(_properties: object) -> tuple[str, *tuple[str, ...]]:
            return (".json",)

        def renaming(properties: PresetRename, _event: bpy.types.Event, _identity: Identity) -> Mapping[str, Value]:
            return {"name": stem_label(properties.stem)}

        return MappingProxyType({
            StoreCommand.APPLY: StoreCommand.APPLY.command(stem, PresetChoice, self.apply_preset),
            StoreCommand.STEP: StoreCommand.STEP.command(stem, Offset, self.step_preset),
            StoreCommand.SAVE: StoreCommand.SAVE.command(stem, PresetSave, self.save_preset, Some(Popup.dialog())),
            StoreCommand.DELETE: StoreCommand.DELETE.command(
                stem, PresetChoice, self.delete_preset, Some(Popup[PresetChoice].confirm(confirm_text="Remove", icon="WARNING", message=partial(asked, "Remove {}")))
            ),
            StoreCommand.IMPORT: StoreCommand.IMPORT.command(stem, Empty, self.import_presets, Some(Open[Empty](extensions=json))),
            StoreCommand.EXPORT: StoreCommand.EXPORT.command(stem, PresetChoice, self.export_preset, Some(Save[PresetChoice](extensions=json))),
            StoreCommand.REPLACE: StoreCommand.REPLACE.command(
                stem, PresetChoice, self.replace_preset, Some(Popup[PresetChoice].confirm(confirm_text="Replace", message=partial(asked, "Replace preset {} with current values?")))
            ),
            StoreCommand.RENAME: StoreCommand.RENAME.command(stem, PresetRename, self.rename_preset, Some(Popup.dialog()), Some(renaming)),
        })

    def apply_preset(self, call: Call[PresetChoice]) -> Outcome[Answer]:
        """Applies the preset."""
        return self.preset.loaded(call.identity, call.properties.stem).bind(partial(self.applied, call.context))

    def step_preset(self, call: Call[Offset]) -> Outcome[Answer]:
        """Applies the preset the offset places from the first one the current values match."""
        step = call.properties.offset
        values = tuple(value for _, value, _ in self.refresh(call.identity))

        def stepped(stored: tuple[T, ...], marks: tuple[bool, ...]) -> Outcome[Answer]:
            return self.applied(call.context, stored[next(((index + step) % len(stored) for index, matched in enumerate(marks) if matched), 0 if step > 0 else -1)])

        return (
            combined(accumulated(values), self.matches(call.context, tuple(held for value in values for held in value.to_option().to_list()))).bind(stepped)
            if values
            else Ok(Unchanged(reason="No presets"))
        )

    def changed(self, identity: Identity, result: Outcome[Answer], /) -> Outcome[Answer]:
        """Publishes edited entries after a write, including a partially completed batch."""
        self.refresh(identity)
        return result

    def save_preset(self, call: Call[PresetSave]) -> Outcome[Answer]:
        """Saves the current values as a preset, invalidating the cached catalog."""
        name, identity = call.properties.name, call.identity

        match claimed(self.preset, identity, name).to_optional():
            case (_, Path() as path) if self.preset.owned(identity, path):
                written = self.current(call.context).bind(partial(self.preset.written, path))
                return self.changed(identity, written.map(lambda _: Done(notes=(("INFO", reported("Replaced {}", path.stem)),))))
            case (_, _):
                return Error(Fault.of(BlenderReason.TAKEN, name, member=self.preset.folder(identity)))
            case None:
                saved = self.current(call.context).bind(partial(self.preset.saved, identity, name))
                return self.changed(identity, saved.map(lambda path: Done(notes=(("INFO", reported("Added {}", path.stem)),))))

    def delete_preset(self, call: Call[PresetChoice]) -> Outcome[Answer]:
        """Deletes the preset file and invalidates the cached catalog."""
        return self.changed(call.identity, user_preset(self.preset, call.identity, call.properties.stem).bind(remove_file).map(lambda _: Done()))

    def import_presets(self, call: Call[Empty]) -> Outcome[Answer]:
        """Copies files into saved presets and invalidates the cached catalog."""
        imported = accumulated(self.preset.imported(call.identity, path) for path in call.paths)
        return self.changed(call.identity, imported.map(lambda paths: Done(notes=tuple(("INFO", reported("Added {}", path.stem)) for path in paths))))

    def export_preset(self, call: Call[PresetChoice]) -> Outcome[Answer]:
        """Writes the preset to files."""
        return accumulated(self.preset.found(call.identity, call.properties.stem).bind(lambda stored: self.preset.exported(stored, path)) for path in call.paths).map(Done.wrote)

    def replace_preset(self, call: Call[PresetChoice]) -> Outcome[Answer]:
        """Replaces the saved preset with the current values and invalidates the cached catalog."""
        return self.changed(call.identity, combined(user_preset(self.preset, call.identity, call.properties.stem), self.current(call.context)).bind(self.preset.written).map(lambda _: Done()))

    def rename_preset(self, call: Call[PresetRename]) -> Outcome[Answer]:
        """Renames the saved preset file and invalidates the cached catalog."""
        identity, name, stem = call.identity, call.properties.name, call.properties.stem
        free = Ok(name).filter_with(
            lambda held: claimed(self.preset, identity, held).filter(lambda pair: pair[0] != stem).is_none(), partial(Fault.of, BlenderReason.TAKEN, name, member=self.preset.folder(identity))
        )

        return self.changed(identity, combined(user_preset(self.preset, identity, stem), free).bind(self.preset.renamed).map(lambda _: Done()))

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes footer buttons."""
        commands = self.commands
        footer = (*steps(commands[StoreCommand.STEP], -1, {"text": ""}), *(OperatorButton(target=commands[command], keywords={"text": ""}) for command in (StoreCommand.SAVE, StoreCommand.IMPORT)))
        return realized(footer, identity).map(lambda buttons: partial(self.shown, identity, buttons))

    def shown(self, identity: Identity, footer: RowDraw, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws one apply button per cached preset without touching the filesystem during `draw()`."""
        commands = self.commands
        catalog = self.catalog(identity)
        valid = tuple((entry[0], held) for entry, value, _ in catalog for held in value.to_option().to_list())
        matched = identity.telemetry.settled(self.matches(context, tuple(value for _, value in valid))).map(lambda marks: dict(zip((stem for stem, _ in valid), marks))).default_value({})

        def drawn_preset(entry: tuple[EnumItem, Outcome[T], bool]) -> None:
            (stem, name, _, _, _), value, user = entry
            line, chosen = layout.row(align=True), {"stem": stem}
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

    def catalog_acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Opens preset paths and prepares the decoded catalog for each presentation."""
        return (PresetPath(), CATALOGS, (Tier.REGISTRIES, self.catalog_scope(identity)))

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires the catalog scope and native preset commands."""
        return (*self.catalog_acquisitions(identity), *self.commands.values())


class Captured(msgspec.Struct, frozen=True, kw_only=True):
    """Preset catalog of selected settings captured from the context owner and applied across a scope."""

    preset: Preset[Snapshot]
    scope: Scoped
    selection: tuple[RnaPath, ...]

    @property
    def key(self) -> Identifier:
        """Menu key shared with the preset listing."""
        return menu_key(self.preset)

    def listing(self) -> Outcome[Listing[Snapshot]]:
        """Resolves the selected settings once into the listing over the scope's context owner."""
        return accumulated(Descriptor.resolve(self.scope.owner_type, path, bpy.types.Property) for path in self.selection).map(
            lambda selected: Listing(preset=self.preset, current=partial(self.current, selected), matches=self.matching, applied=self.spread)
        )

    def current(self, selected: tuple[Descriptor, ...], context: bpy.types.Context) -> Outcome[Snapshot]:
        """Selected settings of the context owner (called only on save/replace)."""
        return context_member(context, self.scope.owner_type).bind(lambda owner: Snapshot.capture(owner, Some(selected)))

    def matching(self, context: bpy.types.Context, stored: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
        """Tests whether each stored preset matches the context owner using direct `Descriptor.read` + `Descriptor.equal` (zero `Snapshot.capture`)."""
        return context_member(context, self.scope.owner_type).bind(lambda owner: accumulated(snapshot_matches(owner, value) for value in stored))

    def spread(self, context: bpy.types.Context, stored: Snapshot) -> Outcome[Answer]:
        """Applies a preset over every owner of the scope, an absent fault per member a preset holds and no owner takes."""
        owner = self.scope.owner_type.__name__

        def finished(outcomes: tuple[WriteReport, ...]) -> Outcome[Answer]:
            match outcomes:
                case ():
                    return Ok(Unchanged(reason=bpy.app.translations.pgettext_rpt("No {} in scope").format(owner)))
                case _:
                    absent = (WriteReport(outcome=Error(Fault.of(Reason.ABSENT, owner, member=rna(path)))) for path in dict.fromkeys(path for outcome in outcomes for path in outcome.skipped))
                    return answered(WriteReport.join((*outcomes, *absent)), "Settings hold preset")

        return self.scope.owners(context).map(lambda owners: tuple(map(stored.apply, owners))).bind(finished)


# --- [OPERATIONS] -----------------------------------------------------------------------


def catalog_for[T: msgspec.Struct](entry: CatalogState[msgspec.Struct], kind: TypeForm[T], /) -> TypeIs[CatalogState[T]]:
    """Identifies the snapshot with entries from the declared decoder type."""
    return entry[0] == kind


def snapshot_matches(root: RnaOwner, snapshot: Snapshot, locked: frozenset[RnaPath] = frozenset()) -> Outcome[bool]:
    """Tests whether every unlocked member and collection length in `snapshot` matches `root` via `Descriptor.read` + `Descriptor.equal`."""
    identifier = rna_definition(root).identifier

    def within(path: RnaPath) -> bool:
        return any(path[: len(prefix)] == prefix for prefix in locked)

    def collection_matches(owner_path: RnaPath, held: Node[Value, RnaPath, RnaPath]) -> bool:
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
                for owner_path, held in snapshot.tree.nodes.items()
                if not within(owner_path)
            )
        )
        if snapshot.struct == identifier
        else Error(Fault.of(Reason.OUTSIDE, root, snapshot.struct, member=identifier))
    )


def menu_key[T: msgspec.Struct](preset: Preset[T], /) -> Identifier:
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


def asked(template: str, _context: bpy.types.Context, properties: PresetChoice, /) -> Outcome[str]:
    """Confirmation text of a translated template over the preset's typed name."""
    return Ok(reported(template, properties.stem, bpy.app.translations.pgettext_iface))


def claimed[T: msgspec.Struct](preset: Preset[T], identity: Identity, name: str) -> Option[tuple[str, T | Path]]:
    """Returns the listed preset whose file name the name takes, compared case-folded."""
    normalized = Preset.stem_of(name).casefold()
    return option.of_optional(next((pair for pair in preset.listed(identity).items() if pair[0].casefold() == normalized), None))


def user_preset[T: msgspec.Struct](preset: Preset[T], identity: Identity, stem: str) -> Outcome[Path]:
    """Returns the user file of a stem, absent fault for a stock preset."""
    return preset.found(identity, stem).bind(
        lambda stored: option.of_optional(try_downcast(Path, stored)).filter(partial(preset.owned, identity)).to_result_with(partial(Fault.of, Reason.ABSENT, preset.folder(identity), member=stem))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

CATALOGS: Final = Resource[dict[tuple[Identifier, object], CatalogState[msgspec.Struct]]](
    made=lambda _: nullcontext({}), renewed=Some(lambda held: {key: (kind, read, read()) for key, (kind, read, _) in held.items()})
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Captured", "Catalog", "Listing", "Offset", "PresetChoice", "PresetRename", "PresetSave", "StoreCommand", "menu_key"]
