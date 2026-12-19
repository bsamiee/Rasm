"""Render set registration, sync commands, and conversion between scenes and view layers."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from functools import cached_property, partial
from itertools import starmap
from types import MappingProxyType
from typing import Annotated, ClassVar, TYPE_CHECKING

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.records.trees import Reparametrized

from ...commands.invocations import Popup, Suppressible
from ...commands.operators import Answer, answered, BoundBody, Call, confirmed, Done, Empty, Operator, tallied, Unchanged
from ...commands.placements import PopupKind, PopupTarget
from ...data.ids.ownership import Mark
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler, Registrable, Resource
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.enums import enum_choices
from ...data.rna.paths import parsed_path, RnaPath, rooted
from ...data.rna.restoration import BeforeAfter
from ...data.rna.snapshots import assigned, Snapshot
from ...errors import HostReason
from ...settings.attachments import Attachment
from ...settings.recovery import Recovery
from ...settings.text import TextRecord
from ...ui.elements.menus import Dropdown, Menu, PresetMenu
from ...ui.layout.lists import ItemList
from ...ui.layout.members import Member
from ...ui.layout.presets import Captured, menu_key
from ...ui.layout.rows import Layout, Opens, OperatorButton, Property, RowContent
from ...ui.layout.sections import Section
from ...ui.layout.tables import SettingsTable
from ..layers.passes import used
from .execution import samples
from .locks import SETTING_LOCKS
from .members import Category, Form, KEY, Members, MemberScope, Membership, Owner, OWNERSHIP, SceneMembership, Sets
from .setups import Capture, SetupScope

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Converting(bpy.types.PropertyGroup):
    """Target form of render set conversion."""

    form: Annotated[str, bpy.props.EnumProperty(name="Render Sets", items=enum_choices(Form), default=Form.COPIES.name)]


class RenderSet[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render set stores, commands binding the set's members on call, menus, and section over the settings its categories sync and what its capture holds."""

    # --- [STATE]

    key: ClassVar[Key] = KEY
    record: ClassVar[TextRecord[Sets]] = TextRecord(key="render_set", form=Sets)
    scenes: ClassVar[Attachment[SceneMembership]] = Attachment(key="render_set", form=SceneMembership, owner=bpy.types.Scene)
    layers: ClassVar[Attachment[Membership]] = Attachment(key="render_set", form=Membership, owner=bpy.types.ViewLayer)
    capture: Capture[C]
    categories: tuple[Category, ...] = ()

    # --- [BINDING]

    def bound(self, identity: Identity) -> Outcome[Members]:
        """Read the registration's bound members or resolve stores and category settings for a caller outside its scope."""

        def resolved() -> Outcome[Members]:
            selections = accumulated(
                accumulated(
                    (parsed_path(setting) if isinstance(setting, str) else Ok(setting)).bind(lambda path: Descriptor.resolve(category.root, path, bpy.types.Property)) for setting in category.settings
                ).map(lambda found: (category, found))
                for category in self.categories
            )
            return combined(
                lambda sets, scenes, layers, selected: Members(
                    identity=identity, sets=sets, scenes=scenes, layers=layers, categories=MappingProxyType(dict(selected)), recovery=Recovery.before_after(identity, "render_set_sync")
                ),
                self.record.attachment.bound(identity),
                self.scenes.bound(identity),
                self.layers.bound(identity),
                selections,
            )

        return self.controls.get(identity).map(lambda held: held.map(fst)).default_with(resolved)

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> Mapping[Callable[[Members, Call[Empty]], Outcome[Answer]] | Callable[[Members, Call[Converting]], Outcome[Answer]], Operator[Empty] | Operator[Converting]]:
        """Set commands keyed by their step, each binding the set's members on call."""
        icons: tuple[tuple[Callable[[Members, Call[Empty]], Outcome[Answer]], rna_enums.IconItems], ...] = (
            (render_set_add, "ADD"),
            (render_set_adopt, "IMPORT"),
            (render_set_restore, "SCENE_DATA"),
            (render_set_unsync, "LOOP_BACK"),
            (render_set_remove, "REMOVE"),
        )

        def message(members: Members, context: bpy.types.Context, _properties: Converting) -> Outcome[tuple[str, ...]]:
            return members.members(context).map(lambda owners: (f"Converts {', '.join(owner.name for owner in owners)} to the form below",))

        converting = Operator.of(Converting, icon=Some("ARROW_LEFTRIGHT"), invoke=Some(Popup.dialog()), draw=Some(partial(confirmed, self.bound, message, ("form",))))
        locking = Operator.of(Empty, icon=Some("LOCKED"), invoke=Some(Suppressible[Empty](message=lambda _context, _record: Ok("Unlocking never-synced member copies every category from source"))))
        return MappingProxyType({
            **{step: Operator.of(Empty, icon=Some(icon))(BoundBody(self.bound, step)) for step, icon in icons},
            render_set_convert: converting(BoundBody(self.bound, render_set_convert)),
            render_set_lock: locking(BoundBody(self.bound, render_set_lock)),
        })

    @cached_property
    def syncs(self) -> tuple[Operator[Empty], ...]:
        """One sync command per category, keyed by its category and confirmed with its change counts."""

        def message(category: Category, members: Members, context: bpy.types.Context, _properties: Empty) -> Outcome[tuple[str, ...]]:
            def counted(rows: tuple[tuple[Reparametrized[Value, RnaPath, RnaPath], ...], ...]) -> tuple[str]:
                changed = tuple(filter(bool, rows))
                settings = sum(map(len, (edit.after for edits in changed for edit in edits)))
                return (f"Writes {settings} {category.title} settings across {len(changed)} render sets",)

            return joined(partial(members.transfers, category), members.captured(category, context), MemberScope(members=members, owner_type=category.root, unlocked=True).owners(context)).map(counted)

        return tuple(
            Operator.of(
                Empty, icon=Some("FILE_REFRESH"), named=Some(f"render_set_sync_{category.key}"), invoke=Some(Popup.dialog()), draw=Some(partial(confirmed, self.bound, partial(message, category), ()))
            )(BoundBody(self.bound, partial(render_set_sync, category)))
            for category in self.categories
        )

    @property
    def listed(self) -> tuple[Operator[Empty] | Operator[Converting], ...]:
        """Commands in menu order."""
        commands = self.commands
        return (commands[render_set_add], commands[render_set_adopt], commands[render_set_restore], *self.syncs, commands[render_set_unsync], commands[render_set_convert])

    # --- [SECTIONS]

    def rows(self, members: Members) -> tuple[RowContent, ...]:
        """Capture rows, member lists, and one settings matrix per category with its setting locks."""
        scope = SetupScope(members=members, capture=self.capture)
        return (
            *self.capture.rows(members, scope),
            Property(target=Member(root=bpy.types.WindowManager, path=(members.sets.name, "across"))),
            ItemList[SceneMembership, bpy.types.Scene](
                key="render_set_scenes",
                collection=Member(root=bpy.types.BlendData, path=("scenes",)),
                active=Some(Member(root=bpy.types.Window, path=("scene",))),
                attachment=Some(self.scenes),
                where=Some(lambda context, _ui, item: members.form(context).bind(lambda form: members.copies(context).map(lambda scenes: item in scenes) if form is Form.COPIES else Ok(False))),
                side=tuple(OperatorButton(target=self.commands[step], keywords={"text": ""}) for step in (render_set_add, render_set_remove, render_set_lock)),
            ),
            ItemList[Membership, bpy.types.ViewLayer](
                key="render_set_layers",
                collection=Member(root=bpy.types.Scene, path=("view_layers",)),
                active=Some(Member(root=bpy.types.Window, path=("view_layer",))),
                attachment=Some(self.layers),
                cells=(Property(target=Member(root=bpy.types.ViewLayer, path=("use",)), keywords={"text": ""}),),
                where=Some(lambda context, _ui, _item: members.form(context).map(lambda form: form is Form.LAYERS)),
            ),
            *(
                Section(
                    key=category.key,
                    header=(Opens(target=PopupTarget(menu_key(category.preset), PopupKind.MENU), keywords={"text": ""}, icon=Some("PRESET")), OperatorButton(target=sync, keywords={"text": ""})),
                    rows=(
                        SettingsTable(
                            scope=MemberScope(members=members, owner_type=category.root, unlocked=False),
                            settings=tuple(descriptor.path for descriptor in members.categories[category]),
                            compound=((bpy.types.CurveMapping, lambda layout, owner, key: layout.template_curve_mapping(owner, key)),),
                            action=Some(lambda identity, setting: SETTING_LOCKS.drawn(setting.path, identity)),
                        ),
                    ),
                )
                for category, sync in zip(self.categories, self.syncs)
            ),
        )

    @property
    def section(self) -> Section:
        """Render set section: setup presets in its header, then rows over the members the drawing identity binds, the set registering what they read."""
        return Section(
            key=self.key,
            header=(Opens(target=PopupTarget(menu_key(self.capture.preset), PopupKind.MENU), keywords={"text": ""}, icon=Some("PRESET")),),
            rows=(Layout(builder=Some(lambda identity: self.controls[identity].map(lambda built: built[1])), prerequisites=(self,)),),
        )

    # --- [REGISTRATION]

    @cached_property
    def controls(self) -> Resource[Outcome[tuple[Members, tuple[RowContent, ...]]]]:
        """Holds the same bound controls during registration and drawing."""
        return Resource(made=lambda identity: nullcontext(self.bound(identity).map(lambda members: (members, self.rows(members)))), prerequisites=(self.record, self.scenes, self.layers))

    @property
    def prerequisites(self) -> tuple[Registrable, ...]:
        """Bound controls over the set, scene, and layer stores."""
        return (self.controls,)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds deferred edit transfer while registered, with the commands, the rows the section draws, and the preset menus over the extension's members."""
        with ExitStack() as stack:

            def acquired(members: Members, rows: tuple[RowContent, ...]) -> Acquisitions:
                deferred = stack.enter_context(identity.scheduler.deferred(partial(propagated, members)))

                def edited(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                    context = bpy.context

                    return rooted(bpy.types.WindowManager, context).map(
                        lambda manager: seq.iter(deferred)(
                            owner
                            for owner in ((scene, context.view_layer) if members.sets.struct(manager).across and scene == context.scene else ())
                            if owner is not None and any(isinstance(owner, category.root) for category in members.categories)
                        )
                    )

                listing = SetupScope(members=members, capture=self.capture).listing
                return (
                    OWNERSHIP,
                    SETTING_LOCKS.operator,
                    *self.commands.values(),
                    *self.syncs,
                    Layout(rows=rows),
                    PresetMenu(source=listing),
                    DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.Scene,), edited)),
                    Menu(
                        key=self.key,
                        description="Create, sync, restore, and convert render sets",
                        body=Dropdown(
                            entries=(
                                *(OperatorButton(target=placed) for placed in self.listed),
                                Opens(target=PopupTarget(listing.key, PopupKind.MENU)),
                                *(Opens(target=PopupTarget(menu_key(category.preset), PopupKind.MENU)) for category in self.categories),
                            )
                        ),
                    ),
                    *(
                        PresetMenu(
                            source=Captured(
                                preset=category.preset,
                                scope=MemberScope(members=members, owner_type=category.root, unlocked=True),
                                selection=tuple(descriptor.path for descriptor in members.categories[category]),
                            )
                        )
                        for category in self.categories
                    ),
                )

            yield self.controls[identity].map(lambda built: acquired(*built))


# --- [OPERATIONS] -----------------------------------------------------------------------


# --- [MEMBERS]


def shown(source: bpy.types.Scene, replaced: Iterable[bpy.types.Scene]) -> None:
    """Shows source in every window showing a replaced scene."""

    def switched(window: bpy.types.Window) -> None:
        window.scene = source

    held = frozenset(replaced)
    seq.iter(switched)(window for manager in bpy.data.window_managers for window in manager.windows if window.scene in held)


def removed(owner: bpy.types.Scene | tuple[bpy.types.Scene, bpy.types.ViewLayer]) -> Outcome[None]:
    """Removes a member scene, or a view layer from its scene."""
    match owner:
        case bpy.types.Scene() as scene:
            return catch(bpy.data.scenes.remove, exception=RuntimeError)(scene).map_error(partial(Fault.of, HostReason.REFUSED, scene))
        case (scene, layer):
            return catch(scene.view_layers.remove, exception=RuntimeError)(layer).map_error(partial(Fault.of, HostReason.REFUSED, layer))


def added(members: Members, source: bpy.types.Scene, name: str, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Scene]:
    """Copies source as retained member under name, the host suffixing a taken name."""

    def copied() -> Outcome[bpy.types.Scene]:
        refused = partial(Fault.of, HostReason.REFUSED, source, member="copy")
        return catch(source.copy, exception=RuntimeError)().map_error(refused).bind(lambda scene: option.of_optional(scene).to_result_with(refused))

    return OWNERSHIP.made(members.identity, copied, filled=lambda scene: assigned(scene, {("name",): name}).map(lambda _: scene), scope=scope, of=Some(source))


def dropped(source: bpy.types.Scene, scenes: tuple[bpy.types.Scene, ...]) -> Outcome[Done]:
    """Shows source in place of copied members, then removes them, noting each removal."""
    shown(source, scenes)
    edits = tuple(removed(scene).map(lambda _: name) for scene in scenes for name in (scene.name,))
    return tallied(edits, tuple(("INFO", f"Removed {name}") for edit in edits for name in edit.to_option().to_list()))


# --- [SYNCHRONIZATION]


def propagated(members: Members, edited: Owner) -> Outcome[Option[str]]:
    """Copies category edits to other unlocked members in one undo step."""

    def wrote(others: tuple[Owner, ...]) -> Outcome[Option[str]]:
        return accumulated(
            Snapshot.capture(edited, Some(selected)).bind(lambda source: accumulated((applied_edit := source.apply(other)).outcome.map(lambda _: applied_edit) for other in others if other != edited))
            for category, selected in members.categories.items()
            if isinstance(edited, category.root)
        ).map(lambda outcomes: Some("Edit Across Render Sets") if any(applied_edit.written for group in outcomes for applied_edit in group) else NOTHING)

    return MemberScope(members=members, owner_type=bpy.types.Scene if isinstance(edited, bpy.types.Scene) else bpy.types.ViewLayer, unlocked=True).owners(bpy.context).bind(wrote)


# --- [STEPS]


def render_set_add(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Copies the source scene as a new member."""
    return members.copies(call.context).bind(lambda scenes: added(members, scenes[0], f"{scenes[0].name} {len(scenes)}")).map(lambda scene: Done(notes=(("INFO", f"Added {scene.name}"),)))


def render_set_adopt(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Adds unmarked scenes to the source render sets."""

    def joined_scenes(source: bpy.types.Scene) -> Outcome[Answer]:
        sources = frozenset(scene for _, mark in OWNERSHIP.held(members.identity) for scene in mark.of.to_list())
        unmarked = tuple(scene for scene in bpy.data.scenes if scene != source and scene not in sources and not scene.is_runtime_data and Mark.read(members.identity, scene).is_none())
        edits = tuple(Mark(key=OWNERSHIP.key, of=Some(source)).write(members.identity, scene).bind(lambda _: assigned(scene, {("use_fake_user",): True})).map(lambda _: scene) for scene in unmarked)
        return tallied(edits, tuple(("INFO", f"Adopted {scene.name}") for edit in edits for scene in edit.to_option().to_list())) if edits else Ok(Unchanged(reason="No unmarked scene to adopt"))

    return members.source(call.context).bind(joined_scenes)


def render_set_restore(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Removes copied members and shows the source scene."""

    def restored(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[Answer]:
        source, *copies = scenes
        return dropped(source, tuple(copies)) if copies else Ok(Unchanged(reason=f"{source.name} holds no copied render set"))

    return members.copies(call.context).bind(restored)


def render_set_sync(category: Category, members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Copies the source settings of a category to unlocked render sets."""
    context, reason = call.context, f"Unlocked render sets match source {category.title} settings"

    def wrote(source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[Answer]:
        return members.transfers(category, source, targets).bind(
            lambda rows: (
                members.applied(source, targets).bind(lambda applied: answered(applied, reason, (("INFO", f"Synced {len(applied.written)} {category.title} settings"),)))
                if any(rows)
                else Ok(Unchanged(reason=reason))
            )
        )

    return joined(wrote, members.captured(category, context), MemberScope(members=members, owner_type=category.root, unlocked=True).owners(context))


def render_set_unsync(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Restores the pre-sync settings of unlocked members, keeping records that fail to restore."""
    return (
        accumulated(
            MemberScope(members=members, owner_type=root, unlocked=True).owners(call.context).bind(lambda owners: accumulated(map(members.recovery.reverted, owners)))
            for root in dict.fromkeys(category.root for category in members.categories)
        )
        .map(lambda groups: sum(held for group in groups for held in group))
        .map(lambda count: Done(notes=(("INFO", f"Restored {count} render set members"),)) if count else Unchanged(reason="No render set holds synced settings"))
    )


def render_set_remove(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Removes the active copied member."""

    def remove_active(source: bpy.types.Scene) -> Outcome[Answer]:
        match call.context.scene:
            case bpy.types.Scene() as scene if scene in OWNERSHIP.serving(members.identity, source):
                return dropped(source, (scene,))
            case _:
                return Error(Fault.of(Reason.ABSENT, call.context.scene, member=OWNERSHIP.key))

    return members.source(call.context).bind(remove_active)


def render_set_lock(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Toggles the sync lock of the active member, first syncing every category into a never-synced member it unlocks."""
    context = call.context

    def configured(owner: Owner) -> Outcome[None]:
        def synced_first(held: Option[BeforeAfter]) -> Outcome[None]:
            return (
                accumulated(
                    members.captured(category, context).bind(lambda source: members.applied(source, targets))
                    for category in members.categories
                    for targets in (tuple(owner.view_layers) if isinstance(owner, bpy.types.Scene) and category.root is bpy.types.ViewLayer else (owner,) if isinstance(owner, category.root) else (),)
                    if targets
                ).map(lambda _: None)
                if held.is_none()
                else Ok(None)
            )

        return members.recovery.stored.read(owner).bind(synced_first)

    def changed(owner: Owner) -> Outcome[Answer]:
        record = members.membership(owner)
        unlocking = record.locked
        return (
            (configured(owner) if unlocking else Ok(None))
            .bind(lambda _: assigned(record, {("locked",): not unlocking}))
            .map(lambda _: Done(notes=(("INFO", f"{'Unlocked' if unlocking else 'Locked'} {owner.name}"),)))
        )

    def selected(form: Form) -> Outcome[Answer]:
        match form:
            case Form.COPIES:
                return rooted(bpy.types.Scene, context).bind(changed)
            case Form.LAYERS:
                return rooted(bpy.types.ViewLayer, context).bind(changed)

    return members.form(context).bind(selected)


def render_set_convert(members: Members, call: Call[Converting]) -> Outcome[Answer]:
    """Transfers render sets between copied scenes and view layers, removing created owners on failure and changing nothing under the current form."""
    form, context = Form[call.properties.form], call.context

    def switched(current: Sets, rollback: ExitStack) -> Outcome[Answer]:
        def committed(names: tuple[str, ...], old: tuple[bpy.types.Scene, ...] = ()) -> Outcome[tuple[str, ...]]:
            def replaced(scene: bpy.types.Scene) -> Outcome[tuple[str, ...]]:
                shown(scene, old)
                return accumulated(map(removed, old)).map(lambda _: names)

            return assigned(current, {("form",): form.name}).map(lambda _: rollback.pop_all()).bind(lambda _: members.source(context).bind(replaced) if old else Ok(names))

        def layered(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[tuple[str, ...]]:
            source, *copies = scenes
            planned = tuple((scene, layer, scene.name if len(layers) == 1 else f"{scene.name} {layer.name}") for scene in copies for layers in (used(scene),) for layer in layers)

            def placed(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, name: str) -> Outcome[tuple[bpy.types.Scene, bpy.types.ViewLayer, bpy.types.ViewLayer]]:
                def created() -> tuple[bpy.types.Scene, bpy.types.ViewLayer, bpy.types.ViewLayer]:
                    target = source.view_layers.new(name)
                    rollback.callback(removed, (source, target))
                    return scene, layer, target

                return catch(created, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, f"{source!r}.view_layers.new({name!r})"))

            def filled(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, target: bpy.types.ViewLayer) -> Outcome[str]:
                membership = members.scenes.struct(scene)
                locked = membership.locked or members.layers.struct(layer).locked
                return (
                    Snapshot
                    .capture(layer)
                    .bind(lambda snapshot: snapshot.apply(target).outcome)
                    .bind(lambda _: samples(scene, layer).map(lambda count: written(target, ("samples",), count).map(lambda _: None)).default_value(Ok(None)))
                    .bind(lambda _: assigned(target, {("use",): membership.rendered}))
                    .bind(lambda _: assigned(members.layers.struct(target), {("locked",): locked}))
                    .map(lambda _: target.name)
                )

            return accumulated(starmap(placed, planned)).bind(lambda targets: accumulated(starmap(filled, targets))).bind(lambda names: committed(names, tuple(copies)))

        def copied(source: bpy.types.Scene) -> Outcome[tuple[str, ...]]:
            def each(selected: bpy.types.ViewLayer) -> Outcome[str]:
                def retained_copy(scene: bpy.types.Scene) -> Outcome[str]:
                    return (
                        accumulated(removed((scene, layer)) for layer in tuple(scene.view_layers) if layer.name != selected.name)
                        .bind(lambda _: assigned(members.scenes.struct(scene), {("locked",): members.layers.struct(selected).locked, ("rendered",): selected.use}))
                        .map(lambda _: scene.name)
                    )

                return added(members, source, selected.name, Some(rollback)).bind(retained_copy)

            return accumulated(map(each, used(source))).bind(committed)

        match Form[current.form], form:
            case Form.COPIES, Form.LAYERS:
                converted = members.copies(context).bind(layered)
            case Form.LAYERS, Form.COPIES:
                converted = members.source(context).bind(copied)
            case _:
                return Ok(Unchanged(reason=f"Render sets use {call.properties.form.lower()}"))
        return converted.map(lambda names: Done(notes=tuple(("INFO", f"Created {name}") for name in names)))

    def held(manager: bpy.types.WindowManager) -> Outcome[Answer]:
        with ExitStack() as rollback:
            return switched(members.sets.struct(manager), rollback)

    return rooted(bpy.types.WindowManager, context).bind(held)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Converting", "RenderSet", "render_set_add", "render_set_convert", "render_set_lock", "render_set_restore", "render_set_unsync"]
