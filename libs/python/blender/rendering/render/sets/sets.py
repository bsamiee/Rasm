"""Render set registration and controls."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from functools import cached_property, partial
from types import MappingProxyType
from typing import ClassVar, TYPE_CHECKING

import bpy
from expression import fst, Ok
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator, with_service
from rasm.addons.operators.results import OperatorResult
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.text import TextRecord
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import parsed_path, rna, RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.items import Content, Layout
from rasm.editors.interface.lists import UIList
from rasm.editors.interface.menus import Menu
from rasm.editors.interface.panels import Panel
from rasm.editors.interface.presets import PresetList
from rasm.editors.interface.properties import properties, Property
from rasm.editors.interface.tables import SettingsTable
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.records.trees import Changed
from rasm.render.sets.cameras import render_set_cameras
from rasm.render.sets.contents import render_set_share_contents
from rasm.render.sets.conversion import Converting, render_set_convert
from rasm.render.sets.copies import render_set_add, render_set_adopt, render_set_remove, render_set_restore
from rasm.render.sets.effects import Capture, SetupScope
from rasm.render.sets.locks import SETTING_LOCKS
from rasm.render.sets.members import Category, Form, KEY, Members, MemberScope, Membership, OWNERSHIP, SceneMembership, Sets
from rasm.render.sets.synchronization import propagated, render_set_lock, render_set_sync, render_set_unsync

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

    def bound(self, addon: Addon) -> Outcome[Members]:
        """Read the registration's bound members or resolve stores and category settings for a caller outside its scope."""
        return self.controls.get(addon).map(lambda held: held.map(fst)).default_with(partial(self._resolve, addon))

    def _resolve(self, addon: Addon) -> Outcome[Members]:
        selections = accumulated(
            accumulated(
                (parsed_path(setting) if isinstance(setting, str) else Ok(setting)).bind(lambda path: Descriptor.resolve(category.root, path, bpy.types.Property)) for setting in category.settings
            ).map(lambda found: (category, found))
            for category in self.categories
        )
        return combined(self.record.attachment.bound(addon), self.scenes.bound(addon), self.layers.bound(addon), selections).map(
            lambda sets, scenes, layers, selected: Members(
                addon=addon, sets=sets, scenes=scenes, layers=layers, categories=MappingProxyType(dict(selected)), recovery=Recovery.before_after(addon.manifest.id, "render_set_sync")
            )
        )

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> Mapping[Callable[[Members, Call], Outcome[OperatorResult]] | Callable[[Members, Call[Converting]], Outcome[OperatorResult]], Operator | Operator[Converting]]:
        """Set commands keyed by their step, each binding the set's members on call."""
        icons: tuple[tuple[Callable[[Members, Call], Outcome[OperatorResult]], rna_enums.IconItems], ...] = (
            (render_set_add, "ADD"),
            (render_set_cameras, "CAMERA_DATA"),
            (render_set_share_contents, "LINKED"),
            (render_set_adopt, "IMPORT"),
            (render_set_restore, "SCENE_DATA"),
            (render_set_unsync, "LOOP_BACK"),
            (render_set_remove, "REMOVE"),
        )

        def message(call: Call[Converting]) -> Outcome[str]:
            owners = self.bound(call.addon).bind(lambda members: members.members(call.context))
            return owners.map(lambda held: f"Converts {', '.join(owner.name for owner in held)} to the form below")

        converting = Operator.of(Converting, icon="ARROW_LEFTRIGHT", invoke=Popup[Converting].dialog(message=message, fields=("form",)))
        locking = Operator.of(icon="LOCKED", invoke=Popup.dialog(message="Unlocking never-synced member copies every category from source", suppressible=True))
        return MappingProxyType({
            **{step: Operator.of(icon=icon)(with_service(self.bound, step)) for step, icon in icons},
            render_set_convert: converting(with_service(self.bound, render_set_convert)),
            render_set_lock: locking(with_service(self.bound, render_set_lock)),
        })

    @cached_property
    def syncs(self) -> tuple[Operator, ...]:
        """One sync command per category, keyed by its category and confirmed with its change counts."""

        def message(category: Category, call: Call) -> Outcome[str]:
            def transfers(members: Members) -> Outcome[tuple[tuple[Changed[Value, RnaPath, RnaPath], ...], ...]]:
                owners = MemberScope(members=members, owner_type=category.root, unlocked=True).owners(call.context)
                return combined(members.captured(category, call.context), owners).bind(partial(members.transfers, category))

            def counted(rows: tuple[tuple[Changed[Value, RnaPath, RnaPath], ...], ...]) -> str:
                changed = tuple(filter(bool, rows))
                settings = sum(map(len, (edit.after for edits in changed for edit in edits)))
                return f"Writes {settings} {category.title} settings across {len(changed)} render sets"

            return self.bound(call.addon).bind(transfers).map(counted)

        return tuple(
            Operator.of(icon="FILE_REFRESH", key=f"render_set_sync_{category.key}", invoke=Popup.dialog(message=partial(message, category), fields=()))(
                with_service(self.bound, partial(render_set_sync, category))
            )
            for category in self.categories
        )

    @property
    def listed(self) -> tuple[Operator | Operator[Converting], ...]:
        """Commands in menu order."""
        commands = self.commands
        return (
            commands[render_set_add],
            commands[render_set_cameras],
            commands[render_set_adopt],
            commands[render_set_restore],
            commands[render_set_share_contents],
            *self.syncs,
            commands[render_set_unsync],
            commands[render_set_convert],
        )

    # --- [SECTIONS]

    @staticmethod
    def _presets(members: Members, category: Category) -> Menu:
        paths = tuple(rna(descriptor.path) for descriptor in members.categories[category])
        return PresetList.settings(category.preset, MemberScope(members=members, owner_type=category.root, unlocked=True), paths).menu()

    def rows(self, members: Members) -> tuple[Content, ...]:
        """Capture rows, member lists, and one settings matrix per category with its setting locks."""
        scope = SetupScope(members=members, capture=self.capture)
        return (
            *self.capture.rows(members, scope),
            Property(DataPath(bpy.types.WindowManager, f"{members.sets.name}.across")),
            UIList(
                key="render_set_scenes",
                collection=DataPath(bpy.types.BlendData, "scenes"),
                active=DataPath(bpy.types.Window, "scene"),
                cells=properties(self.scenes, text=""),
                side=tuple(Button(self.commands[step], text="") for step in (render_set_add, render_set_remove, render_set_lock)),
                where=lambda _addon, context, _ui, item: members.form(context).bind(lambda form: members.copies(context).map(lambda scenes: item in scenes) if form is Form.COPIES else Ok(False)),
            ),
            UIList(
                key="render_set_layers",
                collection=DataPath(bpy.types.Scene, "view_layers"),
                active=DataPath(bpy.types.Window, "view_layer"),
                cells=(*properties(self.layers, text=""), Property(DataPath(bpy.types.ViewLayer, "use"), text="")),
                where=lambda _addon, context, _ui, _item: members.form(context).map(lambda form: form is Form.LAYERS),
            ),
            *(
                Panel(
                    key=category.key,
                    items=(
                        SettingsTable(
                            scope=MemberScope(members=members, owner_type=category.root, unlocked=False),
                            settings=tuple(rna(descriptor.path) for descriptor in members.categories[category]),
                            compound=((bpy.types.CurveMapping, lambda layout, owner, key, _addon: layout.template_curve_mapping(owner, key)),),
                            beside=lambda setting: SETTING_LOCKS.row(setting.path),
                        ),
                    ),
                    header=(Button(self._presets(members, category), text="", icon="PRESET"), Button(sync, text="")),
                    default_closed=True,
                )
                for category, sync in zip(self.categories, self.syncs)
            ),
        )

    @property
    def panel(self) -> Panel:
        """Render set panel: setup presets in its header, then rows over the members the drawing identity binds, the set registering what they read."""
        return Panel(
            key=self.key,
            items=(Layout(build=lambda addon: self.controls[addon].map(lambda built: built[1]), prerequisites=(self,)),),
            header=(
                Layout(
                    build=lambda addon: self.controls[addon].map(lambda built: (Button(SetupScope(members=built[0], capture=self.capture).listing.menu(), text="", icon="PRESET"),)),
                    prerequisites=(self,),
                ),
            ),
            default_closed=True,
        )

    # --- [REGISTRATION]

    @cached_property
    def controls(self) -> Resource[Outcome[tuple[Members, tuple[Content, ...]]]]:
        """Holds the same bound controls during registration and drawing."""
        return Resource(made=lambda addon: nullcontext(self._resolve(addon).map(lambda members: (members, self.rows(members)))), prerequisites=(self.record, self.scenes, self.layers))

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Bound controls over the set, scene, and layer stores."""
        return (self.controls,)

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Outcome[Declarations]]:
        """Holds deferred edit transfer while registered, with the commands, the rows the panel draws, and the preset menus over the extension's members."""
        with ExitStack() as stack:

            def acquired(members: Members, rows: tuple[Content, ...]) -> Declarations:
                deferred = stack.enter_context(addon.scheduler.deferred(partial(propagated, members)))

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
                    Layout(*rows),
                    Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.Scene,), edited)),
                    Menu(
                        key=self.key,
                        description="Create, sync, restore, and convert render sets",
                        items=(*(Button(placed) for placed in self.listed), Button(listing.menu()), *(Button(self._presets(members, category)) for category in self.categories)),
                    ),
                )

            yield self.controls[addon].map(lambda built: acquired(*built))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderSet"]
