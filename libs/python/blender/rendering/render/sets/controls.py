"""Render set registration and controls."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack, nullcontext
from functools import cached_property, partial
from types import MappingProxyType
from typing import ClassVar, TYPE_CHECKING

import bpy
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Layout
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
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.records.faults import accumulated, combined, keyed, Outcome
from rasm.records.fields import Identifier
from rasm.render.sets import commands
from rasm.render.sets.locks import SETTING_LOCKS
from rasm.render.sets.members import CATEGORIES, Category, Form, KEY, Members, MemberScope, Membership, OWNERSHIP, SceneMembership, Sets
from rasm.render.sets.setups import Capture, setup_presets

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------


def _command(step: Callable[[Members, Call], Outcome[OperatorResult]], icon: "rna_enums.IconItems", invoke: Popup | None = None) -> "cached_property[Operator]":
    """States a command of a render set that runs a step over its members."""

    def made[C: msgspec.Struct](held: "RenderSet[C]") -> Operator:
        return Operator.of(icon=icon, invoke=invoke)(with_service(held.bound, step))

    return cached_property(made)


# --- [COMPOSITION] ----------------------------------------------------------------------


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
        return self.controls.get(addon).map(lambda held: held.map(lambda built: built[0])).default_with(partial(self._resolve, addon))

    def _resolve(self, addon: Addon) -> Outcome[Members]:
        selections = keyed((category, accumulated(Descriptor.resolve(category.root, setting, bpy.types.Property) for setting in category.settings)) for category in self.categories)
        return combined(self.shared.bound(addon), self.scenes.bound(addon), self.layers.bound(addon), selections).map(
            lambda sets, scenes, layers, selected: Members(
                addon=addon, sets=sets, scenes=scenes, layers=layers, categories=MappingProxyType(selected), recovery=RevertibleEdit.of(addon.manifest.id, "render_set_sync")
            )
        )

    # --- [COMMANDS]

    add = _command(commands.render_set_add, "ADD")
    add_cameras = _command(commands.render_set_cameras, "CAMERA_DATA")
    adopt = _command(commands.render_set_adopt, "IMPORT")
    restore = _command(commands.render_set_restore, "SCENE_DATA")
    remove = _command(commands.render_set_remove, "REMOVE")
    share_contents = _command(commands.render_set_share_contents, "LINKED")
    unsync = _command(commands.render_set_unsync, "LOOP_BACK")
    lock = _command(commands.render_set_lock, "LOCKED", Popup.dialog(message="Unlocking never-synced member copies every category from source", suppressible=True))

    @cached_property
    def convert(self) -> Operator[commands.Converting]:
        """Command that turns copied scenes into view layers, or back."""

        def message(call: Call[commands.Converting]) -> Outcome[str]:
            owners = self.bound(call.addon).bind(lambda members: members.members(call.context))
            return owners.map(lambda held: f"Converts {', '.join(owner.name for owner in held)} to the form below")

        invoke = Popup[commands.Converting].dialog(message=message, fields=("form",))
        return Operator.of(commands.Converting, icon="ARROW_LEFTRIGHT", invoke=invoke)(with_service(self.bound, commands.render_set_convert))

    @cached_property
    def syncs(self) -> tuple[Operator, ...]:
        """One sync command per category, keyed by its category and confirmed with its change counts."""

        def message(category: Category, call: Call) -> Outcome[str]:
            return (
                self
                .bound(call.addon)
                .bind(lambda members: members.changes(category, call.context))
                .map(lambda change: f"Writes {change[2]} {category.title} settings across {len(change[1])} render sets")
            )

        return tuple(
            Operator.of(icon="FILE_REFRESH", key=f"render_set_sync_{category.key}", invoke=Popup.dialog(message=partial(message, category), fields=()))(
                with_service(self.bound, partial(commands.render_set_sync, category))
            )
            for category in self.categories
        )

    # --- [SECTIONS]

    @property
    def panel(self) -> Panel:
        """Render set panel: setup presets in its header, then rows over the members the drawing identity binds, the set registering what they read."""
        return Panel(
            key=self.key,
            items=(Layout(build=lambda addon: self.controls[addon].map(lambda built: built[2].items), prerequisites=(self,)),),
            header=(Layout(build=lambda addon: self.controls[addon].map(lambda built: built[2].header), prerequisites=(self,)),),
            default_closed=True,
        )

    def _controls(self, members: Members) -> tuple[Members, Menu, Panel]:
        """Builds the panel rows and the menu with the same preset lists and commands."""
        setups = setup_presets(members, self.capture)
        presets = tuple(PresetList.settings(category.preset, MemberScope(members, category.root), category.settings).menu() for category in self.categories)
        header = setups.menu()
        menu = Menu(
            key=self.key,
            description="Create, sync, restore, and convert render sets",
            items=tuple(map(Button, (self.add, self.add_cameras, self.adopt, self.restore, self.share_contents, *self.syncs, self.unsync, self.convert, header, *presets))),
        )
        rows = (
            *self.capture.rows(members, setups),
            Property(DataPath(bpy.types.WindowManager, f"{members.sets.name}.across")),
            UIList(
                key="render_set_scenes",
                collection=DataPath(bpy.types.BlendData, "scenes"),
                active=DataPath(bpy.types.Window, "scene"),
                cells=properties(self.scenes, text=""),
                side=tuple(Button(command, text="") for command in (self.add, self.remove, self.lock)),
                where=lambda _addon, context, _ui, scenes: members.members(context).map(lambda owners: map(frozenset(owners).__contains__, scenes)),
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
                    items=(Table.settings(MemberScope(members, category.root, unlocked=False), category.settings, beside=lambda setting: SETTING_LOCKS.row(setting.path)),),
                    header=(Button(preset, text="", icon="PRESET"), Button(sync, text="")),
                    default_closed=True,
                )
                for category, sync, preset in zip(self.categories, self.syncs, presets, strict=True)
            ),
        )
        return members, menu, Panel(key=self.key, items=rows, header=(Button(header, text="", icon="PRESET"),))

    # --- [REGISTRATION]

    @cached_property
    def controls(self) -> Resource[Outcome[tuple[Members, Menu, Panel]]]:
        """Holds the same bound controls during registration and drawing."""
        return Resource(made=lambda addon: nullcontext(self._resolve(addon).map(self._controls)), prerequisites=(self.shared, self.scenes, self.layers))

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Bound controls over the set, scene, and layer stores."""
        return (self.controls,)

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Outcome[Declarations]]:
        """Holds deferred edit transfer while registered, with the rows the panel draws and the menu, whose buttons register every command and preset."""
        with ExitStack() as stack:

            def acquired(members: Members, menu: Menu, panel: Panel) -> Declarations:
                deferred = stack.enter_context(addon.scheduler.deferred(partial(commands.propagated, members)))

                def edited(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                    context = bpy.context

                    return context_member(context, bpy.types.WindowManager).map(
                        lambda manager: seq.iter(deferred)(
                            owner
                            for owner in ((scene, context.view_layer) if members.sets.struct(manager).across and scene == context.scene else ())
                            if owner is not None and any(isinstance(owner, category.root) for category in members.categories)
                        )
                    )

                return (OWNERSHIP, SETTING_LOCKS.operator, Layout(*panel.items), Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.Scene,), edited)), menu)

            yield self.controls[addon].map(lambda built: acquired(*built))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderSet"]
