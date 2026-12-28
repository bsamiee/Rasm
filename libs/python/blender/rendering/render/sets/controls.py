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
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Content, Layout
from rasm.addons.layout.presets import PresetList
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.layout.tables import Table
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lists import UIList
from rasm.addons.menus import Menu
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator, with_service
from rasm.addons.operators.results import OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.render.sets.commands import (
    Converting,
    propagated,
    render_set_add,
    render_set_adopt,
    render_set_cameras,
    render_set_convert,
    render_set_lock,
    render_set_remove,
    render_set_restore,
    render_set_share_contents,
    render_set_sync,
    render_set_unsync,
)
from rasm.render.sets.locks import SETTING_LOCKS
from rasm.render.sets.members import CATEGORIES, Category, Form, KEY, Members, MemberScope, Membership, OWNERSHIP, SceneMembership, Sets
from rasm.render.sets.setups import Capture, SetupScope

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class RenderSet[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render sets of a file: copies of a scene or its view layers that share settings by category, with their commands, menu and panel.

    Attributes:
        capture: What a setup keeps of a member, `SettingSetups()` for its settings alone.
        categories: Settings members share, each with a sync command, presets and a panel of its own. Every render setting by the job it does while none are named.
    """

    key: ClassVar[Identifier] = KEY
    shared: ClassVar[Attachment[Sets]] = Attachment(key="render_set", form=Sets, owner=bpy.types.WindowManager, text=True)
    scenes: ClassVar[Attachment[SceneMembership]] = Attachment(key="render_set", form=SceneMembership, owner=bpy.types.Scene)
    layers: ClassVar[Attachment[Membership]] = Attachment(key="render_set", form=Membership, owner=bpy.types.ViewLayer)
    capture: Capture[C]
    categories: tuple[Category, ...] = CATEGORIES

    # --- [BINDING]

    def bound(self, addon: Addon) -> Outcome[Members]:
        """Read the registration's bound members or resolve stores and category settings for a caller outside its scope."""
        return self.controls.get(addon).map(lambda held: held.map(fst)).default_with(partial(self._resolve, addon))

    def _resolve(self, addon: Addon) -> Outcome[Members]:
        selections = accumulated(
            accumulated(Descriptor.resolve(category.root, setting, bpy.types.Property) for setting in category.settings).map(lambda found: (category, found)) for category in self.categories
        )
        return combined(self.shared.bound(addon), self.scenes.bound(addon), self.layers.bound(addon), selections).map(
            lambda sets, scenes, layers, selected: Members(
                addon=addon, sets=sets, scenes=scenes, layers=layers, categories=MappingProxyType(dict(selected)), recovery=RevertibleEdit.of(addon.manifest.id, "render_set_sync")
            )
        )

    # --- [COMMANDS]

    def _command(self, step: Callable[[Members, Call], Outcome[OperatorResult]], icon: "rna_enums.IconItems") -> Operator:
        return Operator.of(icon=icon)(with_service(self.bound, step))

    @cached_property
    def add(self) -> Operator:
        """Command that copies the source scene as a member."""
        return self._command(render_set_add, "ADD")

    @cached_property
    def add_cameras(self) -> Operator:
        """Command that gives each camera a member of its own."""
        return self._command(render_set_cameras, "CAMERA_DATA")

    @cached_property
    def adopt(self) -> Operator:
        """Command that takes the other scenes of the file in as members."""
        return self._command(render_set_adopt, "IMPORT")

    @cached_property
    def restore(self) -> Operator:
        """Command that removes every copied member."""
        return self._command(render_set_restore, "SCENE_DATA")

    @cached_property
    def remove(self) -> Operator:
        """Command that removes the member shown."""
        return self._command(render_set_remove, "REMOVE")

    @cached_property
    def share_contents(self) -> Operator:
        """Command that links the world and new objects of a member to the others."""
        return self._command(render_set_share_contents, "LINKED")

    @cached_property
    def unsync(self) -> Operator:
        """Command that takes back what syncing wrote."""
        return self._command(render_set_unsync, "LOOP_BACK")

    @cached_property
    def convert(self) -> Operator[Converting]:
        """Command that turns copied scenes into view layers, or back."""

        def message(call: Call[Converting]) -> Outcome[str]:
            owners = self.bound(call.addon).bind(lambda members: members.members(call.context))
            return owners.map(lambda held: f"Converts {', '.join(owner.name for owner in held)} to the form below")

        invoke = Popup[Converting].dialog(message=message, fields=("form",))
        return Operator.of(Converting, icon="ARROW_LEFTRIGHT", invoke=invoke)(with_service(self.bound, render_set_convert))

    @cached_property
    def lock(self) -> Operator:
        """Command that keeps a member from edits of the others, or lets them through again."""
        invoke = Popup.dialog(message="Unlocking never-synced member copies every category from source", suppressible=True)
        return Operator.of(icon="LOCKED", invoke=invoke)(with_service(self.bound, render_set_lock))

    @cached_property
    def syncs(self) -> tuple[Operator, ...]:
        """One sync command per category, keyed by its category and confirmed with its change counts."""

        def message(category: Category, call: Call) -> Outcome[str]:
            def transfers(members: Members) -> Outcome[tuple[Mapping[str, Value], ...]]:
                owners = MemberScope(members=members, owner_type=category.root, unlocked=True).owners(call.context)
                return combined(members.captured(category, call.context), owners).bind(partial(members.transfers, category))

            def counted(rows: tuple[Mapping[str, Value], ...]) -> str:
                return f"Writes {sum(map(len, rows))} {category.title} settings across {sum(map(bool, rows))} render sets"

            return self.bound(call.addon).bind(transfers).map(counted)

        return tuple(
            Operator.of(icon="FILE_REFRESH", key=f"render_set_sync_{category.key}", invoke=Popup.dialog(message=partial(message, category), fields=()))(
                with_service(self.bound, partial(render_set_sync, category))
            )
            for category in self.categories
        )

    # --- [SECTIONS]

    @staticmethod
    def _presets(members: Members, category: Category) -> Menu:
        paths = tuple(descriptor.path for descriptor in members.categories[category])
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
                side=tuple(Button(command, text="") for command in (self.add, self.remove, self.lock)),
                where=lambda _addon, context, _ui, scenes: (
                    members.form(context).bind(lambda form: members.copies(context) if form is Form.COPIES else Ok(())).map(lambda copies: map(frozenset(copies).__contains__, scenes))
                ),
            ),
            UIList(
                key="render_set_layers",
                collection=DataPath(bpy.types.Scene, "view_layers"),
                active=DataPath(bpy.types.Window, "view_layer"),
                cells=(*properties(self.layers, text=""), Property(DataPath(bpy.types.ViewLayer, "use"), text="")),
                where=lambda _addon, context, _ui, layers: members.form(context).map(lambda form: (form is Form.LAYERS,) * len(layers)),
            ),
            *(
                Panel(
                    key=category.key,
                    items=(
                        Table.settings(
                            MemberScope(members=members, owner_type=category.root, unlocked=False),
                            tuple(descriptor.path for descriptor in members.categories[category]),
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
        return Resource(made=lambda addon: nullcontext(self._resolve(addon).map(lambda members: (members, self.rows(members)))), prerequisites=(self.shared, self.scenes, self.layers))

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
                    *(self.add, self.add_cameras, self.adopt, self.restore, self.share_contents, self.unsync, self.convert, self.remove, self.lock),
                    *self.syncs,
                    Layout(*rows),
                    Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.Scene,), edited)),
                    Menu(
                        key=self.key,
                        description="Create, sync, restore, and convert render sets",
                        items=(
                            *map(Button, (self.add, self.add_cameras, self.adopt, self.restore, self.share_contents, *self.syncs, self.unsync)),
                            Button(self.convert),
                            Button(listing.menu()),
                            *(Button(self._presets(members, category)) for category in self.categories),
                        ),
                    ),
                )

            yield self.controls[addon].map(lambda built: acquired(*built))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderSet"]
