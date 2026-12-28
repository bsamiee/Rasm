"""List, apply and edit the presets of a record or of settings on Blender's data."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, nullcontext
from dataclasses import dataclass
from functools import cached_property, partial
from pathlib import Path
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
from rasm.addons.commands.operators import Draw, Empty, Invoke, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, answered, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.addons.registration.forms import Callbacks
from rasm.addons.registration.registries import PresetPath
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.presets import Preset
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import EnumItem, IconedItem, items_or_none
from rasm.datablocks.rna.paths import parsed_path, rna, RnaPath
from rasm.datablocks.rna.structs import BpyStruct, context_member, is_collection, rna_definition, RnaOwner, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.items import Content, drawing
from rasm.editors.interface.menus import Menu
from rasm.editors.interface.properties import icon_view, Property
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import remove_file
from rasm.records.names import label
from rasm.records.trees import Node

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

NAME: Final = AddPresetBase.__annotations__["name"]

# --- [TYPES] ----------------------------------------------------------------------------

type Entries[T] = tuple[tuple[EnumItem, Outcome[T], bool], ...]
type Listed[T] = tuple[TypeForm[T], Callable[[], Entries[T]], Entries[T]]


class StepForm(bpy.types.PropertyGroup):
    """Signed number of steps a button moves by."""

    offset: Annotated[int, bpy.props.IntProperty(name="Offset", description="Signed step count", options={"HIDDEN"})]


class PresetForm(bpy.types.PropertyGroup):
    """Preset a button names."""

    preset: Annotated[str, bpy.props.StringProperty(name="Preset", description="Preset file stem", options={"HIDDEN"})]


class NamedPresetForm(PresetForm):
    """Preset with the name a dialog asks for."""

    name: NAME


class PickedPreset(bpy.types.PropertyGroup):
    """Preset a gallery shows, each gallery declaring the enum of its own presets in a subclass."""

    picked: Annotated[str, bpy.props.StringProperty(name="Picked", description="Stem of the preset the gallery shows", options={"HIDDEN"})]
    preset: str


@dataclass(frozen=True, slots=True, kw_only=True)
class _PresetCommands:
    apply: Operator[PresetForm]
    step: Operator[StepForm]
    save: Operator[NamedPresetForm]
    replace: Operator[PresetForm]
    rename: Operator[NamedPresetForm]
    delete: Operator[PresetForm]
    load: Operator[Empty]
    export: Operator[PresetForm]

    def __iter__(self) -> Generator[Operator[PresetForm] | Operator[StepForm] | Operator[NamedPresetForm] | Operator[Empty]]:
        yield from (self.apply, self.step, self.save, self.replace, self.rename, self.delete, self.load, self.export)


class PresetList[T: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Presets under apply buttons with commands to save, step, replace, rename, delete, import and export them.

    `current` reads what a save stores and `apply` writes a preset. `matches` marks the presets in force, those equal to `current` unless stated.
    """

    preset: Preset[T]
    current: Callable[[Identity, bpy.types.Context], Outcome[T]]
    apply: Callable[[Identity, bpy.types.Context, T], Outcome[Answer]]
    matches: Callable[[Identity, bpy.types.Context, tuple[T, ...]], Outcome[tuple[bool, ...]]] | None = None

    @staticmethod
    def settings(preset: Preset[Snapshot], scope: Scoped, paths: tuple[str, ...], /) -> "PresetList[Snapshot]":
        """Presets of properties by data path, saved from the scope's owner in context and applied to every owner."""
        owner = scope.owner_type

        def current(_identity: Identity, context: bpy.types.Context) -> Outcome[Snapshot]:
            chosen = accumulated(parsed_path(path).bind(lambda steps: Descriptor.resolve(owner, steps, bpy.types.Property)) for path in paths)
            return combined(context_member(context, owner), chosen).bind(lambda held, selected: Snapshot.capture(held, Some(selected)))

        def matching(_identity: Identity, context: bpy.types.Context, stored: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
            return context_member(context, owner).bind(lambda held: accumulated(snapshot_matches(held, value) for value in stored))

        def spread(_identity: Identity, context: bpy.types.Context, stored: Snapshot) -> Outcome[Answer]:
            def finished(outcomes: tuple[WriteReport, ...]) -> Outcome[Answer]:
                if not outcomes:
                    return Ok(Unchanged(reason=bpy.app.translations.pgettext_rpt("No {} in scope").format(owner.__name__)))
                untaken = dict.fromkeys(path for outcome in outcomes for path in outcome.skipped)
                absent = (WriteReport(outcome=Error(Fault.of(Reason.ABSENT, owner.__name__, member=rna(path)))) for path in untaken)
                return answered(WriteReport.join((*outcomes, *absent)), "Settings hold preset")

            return scope.owners(context).map(lambda owners: tuple(map(stored.apply, owners))).bind(finished)

        return PresetList(preset=preset, current=current, apply=spread, matches=matching)

    # --- [PRESENTATIONS]

    def menu(self, *items: Content) -> Menu:
        """Returns the searchable menu of the presets, further items after them."""
        title = label(self.preset.key)
        return Menu(key=f"{self.preset.key}_presets", title=f"{title} Presets", description=f"Apply, add, or import {title.lower()} presets", items=(self, *items), search=True)

    def gallery(self, tile: Callable[[Identity, bpy.types.Context | None, T], Option[int]], /) -> "PresetGallery[T]":
        """Returns the presets as preview icons, each under the icon `tile` returns."""
        return PresetGallery(self, tile)

    # --- [ENTRIES]

    @property
    def _slot(self) -> tuple[Identifier, object]:
        return self.preset.key, self.preset.decoder.type

    def entries(self, identity: Identity, /) -> Entries[T]:
        """Returns the decoded presets without reading a file."""
        held = _LISTED.get(identity).bind(lambda lists: option.of_optional(lists.get(self._slot)))
        return next((listed[2] for listed in held.to_list() if _lists(listed, self.preset.decoder.type)), ())

    def _reload(self, identity: Identity, /) -> Entries[T]:
        def read() -> Entries[T]:
            sources = self.preset.listed(identity)
            return tuple((entry, self.preset.read(source), self.preset.owned(identity, source)) for entry in self.preset.entries(sources) if (source := sources.get(entry[0])) is not None)

        entries = read()
        seq.iter(lambda lists: lists.update({self._slot: (self.preset.decoder.type, read, entries)}))(_LISTED.get(identity).to_list())
        return entries

    def _matched(self, identity: Identity, context: bpy.types.Context, values: tuple[T, ...], /) -> Outcome[tuple[bool, ...]]:
        return self.current(identity, context).map(lambda held: tuple(held == value for value in values)) if self.matches is None else self.matches(identity, context, values)

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> _PresetCommands:
        """Operators over the presets, one set per preset key."""
        key = self.preset.key

        def json(_properties: object) -> tuple[str, *tuple[str, ...]]:
            return (".json",)

        def asked(template: str, _context: bpy.types.Context, properties: PresetForm) -> Outcome[str]:
            return Ok(bpy.app.translations.pgettext_iface(template).format(_shown(properties.preset)))

        def named(properties: NamedPresetForm, _event: bpy.types.Event, _identity: Identity) -> Mapping[str, Value]:
            return {"name": _shown(properties.preset)}

        return _PresetCommands(
            apply=settings_command(f"apply_{key}", PresetForm, self._apply, icon="PRESET", undo=True),
            step=settings_command(f"step_{key}", StepForm, self._step, icon="FORWARD", undo=True),
            save=settings_command(f"save_{key}", NamedPresetForm, self._save, icon="ADD", invoke=Popup.dialog()),
            replace=settings_command(
                f"replace_{key}", PresetForm, self._replace, icon="FILE_REFRESH", invoke=Popup.confirm(confirm_text="Replace", message=partial(asked, "Replace preset {} with current values?"))
            ),
            rename=settings_command(f"rename_{key}", NamedPresetForm, self._rename, icon="GREASEPENCIL", invoke=Popup.dialog(), seed=named),
            delete=settings_command(f"delete_{key}", PresetForm, self._delete, icon="X", invoke=Popup.confirm(confirm_text="Remove", icon="WARNING", message=partial(asked, "Remove {}"))),
            load=settings_command(f"import_{key}", Empty, self._import, icon="IMPORT", invoke=Open(extensions=json)),
            export=settings_command(f"export_{key}", PresetForm, self._export, icon="EXPORT", invoke=Save(extensions=json)),
        )

    def _written(self, identity: Identity, result: Outcome[Answer], /) -> Outcome[Answer]:
        self._reload(identity)
        return result

    def _user_file(self, identity: Identity, stem: str, /) -> Outcome[Path]:
        absent = partial(Fault.of, Reason.ABSENT, self.preset.folder(identity), member=stem)
        return self.preset.found(identity, stem).bind(lambda stored: option.of_optional(try_downcast(Path, stored)).filter(partial(self.preset.owned, identity)).to_result_with(absent))

    def _holder(self, identity: Identity, name: str, /) -> tuple[str, T | Path] | None:
        """Finds the preset whose file name a typed name takes, letter case aside."""
        wanted = Preset.stem_of(name).casefold()
        return next((held for held in self.preset.listed(identity).items() if held[0].casefold() == wanted), None)

    def _apply(self, call: Call[PresetForm]) -> Outcome[Answer]:
        """Apply the preset."""
        return self.preset.loaded(call.identity, call.properties.preset).bind(partial(self.apply, call.identity, call.context))

    def _step(self, call: Call[StepForm]) -> Outcome[Answer]:
        """Apply the preset before or after the one in force."""
        step, read = call.properties.offset, tuple(value for _, value, _ in self._reload(call.identity))

        def stepped(stored: tuple[T, ...], marks: tuple[bool, ...]) -> Outcome[Answer]:
            start = 0 if step > 0 else -1
            return self.apply(call.identity, call.context, stored[next(((index + step) % len(stored) for index, held in enumerate(marks) if held), start)])

        values = accumulated(read)
        return values.bind(lambda stored: self._matched(call.identity, call.context, stored).bind(partial(stepped, stored))) if read else Ok(Unchanged(reason="No presets"))

    def _save(self, call: Call[NamedPresetForm]) -> Outcome[Answer]:
        """Save the current values as a preset."""
        name, identity = call.properties.name, call.identity
        current = self.current(identity, call.context)
        match self._holder(identity, name):
            case None:
                return self._written(identity, current.bind(partial(self.preset.saved, identity, name)).map(partial(_noted, "Added {}")))
            case _, Path() as path if self.preset.owned(identity, path):
                return self._written(identity, current.bind(partial(self.preset.written, path)).map(partial(_noted, "Replaced {}")))
            case _:
                return Error(Fault.of(BlenderReason.TAKEN, name, member=self.preset.folder(identity)))

    def _replace(self, call: Call[PresetForm]) -> Outcome[Answer]:
        """Replace the preset with the current values."""
        file = self._user_file(call.identity, call.properties.preset)
        return self._written(call.identity, combined(file, self.current(call.identity, call.context)).bind(self.preset.written).map(lambda _: Done()))

    def _rename(self, call: Call[NamedPresetForm]) -> Outcome[Answer]:
        """Rename the preset."""
        identity, name, stem = call.identity, call.properties.name, call.properties.preset
        holder = self._holder(identity, name)
        free: Outcome[str] = Ok(name) if holder is None or holder[0] == stem else Error(Fault.of(BlenderReason.TAKEN, name, member=self.preset.folder(identity)))
        return self._written(identity, combined(self._user_file(identity, stem), free).bind(self.preset.renamed).map(lambda _: Done()))

    def _delete(self, call: Call[PresetForm]) -> Outcome[Answer]:
        """Delete the preset."""
        return self._written(call.identity, self._user_file(call.identity, call.properties.preset).bind(remove_file).map(lambda _: Done()))

    def _import(self, call: Call[Empty]) -> Outcome[Answer]:
        """Copy preset files into the saved presets."""
        added = accumulated(self.preset.imported(call.identity, path) for path in call.paths)
        return self._written(call.identity, added.map(lambda paths: Done(notes=tuple(note for path in paths for note in _noted("Added {}", path).notes))))

    def _export(self, call: Call[PresetForm]) -> Outcome[Answer]:
        """Write the preset to a file."""
        return self.preset.found(call.identity, call.properties.preset).bind(lambda stored: accumulated(self.preset.exported(stored, path) for path in call.paths)).map(Done.wrote)

    # --- [REGISTRATION]

    def listing(self, identity: Identity, /) -> Acquisitions:
        """Acquires the preset folders and the decoded presets."""

        @contextmanager
        def read() -> Generator[Outcome[None]]:
            if self._slot not in _LISTED[identity]:
                self._reload(identity)
            yield Ok(None)

        return (PresetPath(), _LISTED, (Tier.REGISTRIES, read()))

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires the decoded presets and their operators."""
        return (*self.listing(identity), *self.commands)

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Realizes the buttons under the presets."""
        commands = self.commands
        footer = (*step_buttons(commands.step, -1, text=""), Button(commands.save, text=""), Button(commands.load, text=""))
        return drawing(identity, footer).map(lambda buttons: partial(self._shown, buttons))

    def _shown(self, footer: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, identity: Identity) -> None:
        commands, entries = self.commands, self.entries(identity)
        read = tuple((entry[0], held) for entry, value, _ in entries for held in value.to_option().to_list())
        marks = identity.telemetry.settled(self._matched(identity, context, tuple(value for _, value in read))).default_value(())
        matched = frozenset(stem for (stem, _), held in zip(read, marks, strict=False) if held)

        for (stem, name, *_), value, owned in entries:
            line, chosen = layout.row(align=True), {"preset": stem}
            if identity.telemetry.settled(value).is_some():
                Button(Placement(commands.apply, chosen), text=name, translate=False, icon="CHECKMARK" if stem in matched else "BLANK1").draw(line, context, identity)
            else:
                line.label(text=name, translate=False, icon="ERROR")
            for command in (commands.replace, commands.rename, commands.export, commands.delete) if owned else (commands.export,):
                Button(Placement(command, chosen), text="").draw(line, context, identity)
        layout.separator()
        footer(layout.row(align=True), context, data, identity)


@dataclass(frozen=True, eq=False)
class PresetGallery[T: msgspec.Struct]:
    """Presets as preview icons, a pick applying its preset."""

    presets: PresetList[T]
    tile: Callable[[Identity, bpy.types.Context | None, T], Option[int]]

    @cached_property
    def _picked(self) -> Attachment[PickedPreset]:
        key = self.presets.preset.key
        definition = bpy.props.EnumProperty(name=label(key), description="Preset to apply", items=())
        form: type[PickedPreset] = type(f"Pick_{key}", (PickedPreset,), {"__doc__": f"{label(key)} preset the gallery shows", "__annotations__": {"preset": definition}})
        return Attachment(key=f"{key}_pick", form=form, owner=bpy.types.WindowManager, callbacks=Some(self._picking))

    def _items(self, identity: Identity, context: bpy.types.Context | None, /) -> tuple[IconedItem, ...]:
        return tuple(
            (stem, name, description, self.tile(identity, context, value).default_value(0), number)
            for (stem, name, description, _, number), found, _ in self.presets.entries(identity)
            for value in found.to_option().to_list()
        )

    def _numbers(self, identity: Identity, /) -> Mapping[str, int]:
        return {stem: number for (stem, _, _, _, number), found, _ in self.presets.entries(identity) if found.is_ok()}

    @contextmanager
    def _picking(self, identity: Identity) -> Generator[Mapping[str, Callbacks[PickedPreset]]]:
        title = self.presets.commands.apply.title

        def applied(stem: str) -> Outcome[Option[str]]:
            answer = self.presets.preset.loaded(identity, stem).bind(partial(self.presets.apply, identity, bpy.context))
            return answer.map(lambda held: Some(title) if isinstance(held, Done) else NOTHING)

        def shown(owner: PickedPreset) -> int:
            numbers = self._numbers(identity)
            return numbers.get(owner.picked, next(iter(numbers.values()), 0))

        def picked(owner: PickedPreset, value: int) -> None:
            for stem in (stem for stem, number in self._numbers(identity).items() if number == value):
                owner.picked = stem
                deferred(stem)

        with identity.scheduler.deferred(applied) as deferred:
            yield {"preset": Callbacks(items=lambda _owner, context: items_or_none(self._items(identity, context)), get=shown, set=picked)}

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires the decoded presets and the pick."""
        return (*self.presets.listing(identity), *acquired_rows((self._picked,)))

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the pick once."""
        return Property(DataPath(self._picked, "preset"), draw=icon_view).drawn(identity)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COMMANDS]


def settings_command[F: bpy.types.PropertyGroup](
    key: Identifier,
    form: type[F],
    run: Callable[[Call[F]], Outcome[Answer]],
    /,
    *,
    icon: "rna_enums.IconItems",
    undo: bool = False,
    invoke: Invoke[F] | None = None,
    seed: Callable[[F, bpy.types.Event, Identity], Mapping[str, Value]] | None = None,
) -> Operator[F]:
    """Builds an operator only the package's own buttons run."""
    options = frozenset({"INTERNAL", "UNDO"}) if undo else frozenset({"INTERNAL"})
    return Operator(form=form, run=run, named=Some(key), icon=Some(icon), options=options, invoke=option.of_optional(invoke), seed=option.of_optional(seed))


def step_buttons(command: Operator[StepForm], back: int, /, *, text: str | None = None) -> tuple[Button, Button]:
    """Returns the buttons stepping back and forward, `back` the sign of an earlier step."""
    return Button(Placement(command, {"offset": back}), text=text, icon="BACK"), Button(Placement(command, {"offset": -back}), text=text, icon="FORWARD")


def _noted(template: str, path: Path, /) -> Done:
    return Done(notes=(("INFO", bpy.app.translations.pgettext_rpt(template).format(_shown(path.stem))),))


def _shown(stem: str, /) -> str:
    return stem.replace("_", " ")


# --- [MATCHING]


def snapshot_matches(root: RnaOwner, snapshot: Snapshot, locked: frozenset[RnaPath] = frozenset(), /) -> Outcome[bool]:
    """Whether every unlocked member and collection length in a snapshot holds on a live struct, read without a capture."""
    identifier = rna_definition(root).identifier

    def within(path: RnaPath) -> bool:
        return any(path[: len(prefix)] == prefix for prefix in locked)

    def sized(path: RnaPath, held: Node[Value, RnaPath, RnaPath]) -> bool:
        return struct_at(root, path).map(lambda live: not is_collection(live) or len(live) == len(held.children)).default_value(value=False)

    def equal(path: RnaPath, desired: Value) -> bool:
        return within(path) or Descriptor.located(root, path).to_option().map(lambda found: found[1].equal(found[1].read(found[0]), desired)).default_value(value=False)

    if snapshot.struct != identifier:
        return Error(Fault.of(Reason.OUTSIDE, root, snapshot.struct, member=identifier))
    return Ok(all(sized(path, held) and all(equal((*path, *member), value) for member, value in held.rows) for path, held in snapshot.tree.nodes.items() if not within(path)))


def _lists[T: msgspec.Struct](listed: Listed[msgspec.Struct], kind: TypeForm[T], /) -> TypeIs[Listed[T]]:
    return listed[0] == kind


# --- [COMPOSITION] ----------------------------------------------------------------------

_LISTED: Final = Resource[dict[tuple[Identifier, object], Listed[msgspec.Struct]]](
    made=lambda _: nullcontext({}), renewed=Some(lambda held: {key: (kind, read, read()) for key, (kind, read, _) in held.items()})
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PresetList"]
