"""Render set registration and controls."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from functools import cached_property, partial
from types import MappingProxyType
from typing import ClassVar, TYPE_CHECKING

import bpy
from expression import fst, Ok, Some
from expression.collections import seq
import msgspec

from rasm.addons.commands.calls import BoundBody, Call
from rasm.addons.commands.dialogs import confirmed, Popup, Suppressible
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import PopupKind, PopupTarget
from rasm.addons.commands.results import Answer
from rasm.addons.lifecycle.callbacks import DepsgraphHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Registrable
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.text import TextRecord
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import parsed_path, RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.editors.elements.menus import Dropdown, Menu, PresetMenu
from rasm.editors.layout.buttons import Opens, OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.lists.items import ItemList
from rasm.editors.layout.members import Member
from rasm.editors.layout.presets import Captured, menu_key
from rasm.editors.layout.rows import Layout, RowContent
from rasm.editors.layout.sections import Section
from rasm.editors.layout.tables import SettingsTable
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.records.trees import Changed
from rasm.render_sessions.setups.conversion import Converting, render_set_convert
from rasm.render_sessions.setups.copies import render_set_add, render_set_adopt, render_set_remove, render_set_restore
from rasm.render_sessions.setups.effects import Capture, SetupScope
from rasm.render_sessions.setups.locks import SETTING_LOCKS
from rasm.render_sessions.setups.members import Category, Form, KEY, Members, MemberScope, Membership, OWNERSHIP, SceneMembership, Sets
from rasm.render_sessions.setups.synchronization import propagated, render_set_lock, render_set_sync, render_set_unsync

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class RenderSet[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render set storage, registered commands, menus and settings panels."""

    key: ClassVar[Identifier] = KEY
    record: ClassVar[TextRecord[Sets]] = TextRecord(key="render_set", form=Sets)
    scenes: ClassVar[Attachment[SceneMembership]] = Attachment(key="render_set", form=SceneMembership, owner=bpy.types.Scene)
    layers: ClassVar[Attachment[Membership]] = Attachment(key="render_set", form=Membership, owner=bpy.types.ViewLayer)
    capture: Capture[C]
    categories: tuple[Category, ...] = ()

    # --- [BINDING]

    def bound(self, identity: Identity) -> Outcome[Members]:
        """Read the registration's bound members or resolve stores and category settings for a caller outside its scope."""
        return self.controls.get(identity).map(lambda held: held.map(fst)).default_with(partial(self._resolve, identity))

    def _resolve(self, identity: Identity) -> Outcome[Members]:
        selections = accumulated(
            accumulated(
                (parsed_path(setting) if isinstance(setting, str) else Ok(setting)).bind(lambda path: Descriptor.resolve(category.root, path, bpy.types.Property)) for setting in category.settings
            ).map(lambda found: (category, found))
            for category in self.categories
        )
        return combined(self.record.attachment.bound(identity), self.scenes.bound(identity), self.layers.bound(identity), selections).map(
            lambda sets, scenes, layers, selected: Members(
                identity=identity, sets=sets, scenes=scenes, layers=layers, categories=MappingProxyType(dict(selected)), recovery=Recovery.before_after(identity.manifest.id, "render_set_sync")
            )
        )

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
            def counted(rows: tuple[tuple[Changed[Value, RnaPath, RnaPath], ...], ...]) -> tuple[str]:
                changed = tuple(filter(bool, rows))
                settings = sum(map(len, (edit.after for edits in changed for edit in edits)))
                return (f"Writes {settings} {category.title} settings across {len(changed)} render sets",)

            return (
                combined(members.captured(category, context), MemberScope(members=members, owner_type=category.root, unlocked=True).owners(context))
                .bind(partial(members.transfers, category))
                .map(counted)
            )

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
        return Resource(made=lambda identity: nullcontext(self._resolve(identity).map(lambda members: (members, self.rows(members)))), prerequisites=(self.record, self.scenes, self.layers))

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

                    return context_member(context, bpy.types.WindowManager).map(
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
                    DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=when_updated((bpy.types.Scene,), edited)),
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderSet"]
