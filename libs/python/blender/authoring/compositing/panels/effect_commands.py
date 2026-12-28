"""Compositor effect commands, file drops and the Add menu."""

from collections.abc import Callable
from functools import cached_property, partial
from typing import Annotated, Final, TYPE_CHECKING

from bl_ui.properties_compositor import SCENE_MT_add_compositor_effect
import bpy
from expression import option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall, PopupTarget
from rasm.addons.operators.file_browser import OpenFiles
from rasm.addons.operators.file_handlers import FileHandler
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.forms import PropertyCallbacks, with_callbacks
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.entries import Named, Toward
from rasm.compositing.effects.inputs import defaulted
from rasm.compositing.effects.installation import CompositorEffect, FromFile
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member, rna_definition
from rasm.editors.elements.menus import Append, Menu, Submenus
from rasm.editors.layout.buttons import Opens, OperatorButton
from rasm.records.faults import accumulated, Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

TREE_ICON: Final = Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty).prop.enum_items[rna_definition(bpy.types.CompositorNodeTree).identifier].icon

# --- [TYPES] ----------------------------------------------------------------------------


class Choice(bpy.types.PropertyGroup):
    """Offered effect a command adds, its items the offering rows."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Effect", description="Offered effect", items=())]


class Shift(Named):
    """Named entry and requested move."""

    toward: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Toward",
            items=enum_items((
                *((move.name, move.name.title(), f"Move effect one place {move.name.lower()} the stack") for move in Toward),
                ("PROCESSING_ORDER", "Processing Order", "Move effect into processing order"),
            )),
            default="PROCESSING_ORDER",
        ),
    ]


class EffectCommands(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Operators and menu entries for one effect catalog."""

    catalog: EffectCatalog

    @cached_property
    def choice(self) -> type[Choice]:
        """Form choosing one offered effect, an item per row under its key, title, and record documentation."""
        return with_callbacks(Choice, kind=PropertyCallbacks(items=enum_items((row.kind, row.title, row.description) for row in self.catalog.rows)))

    @cached_property
    def adding(self) -> Operator[Choice]:
        """Command adding the chosen effect at its rank."""
        return Operator.of(self.choice)(self.add_effect)

    @cached_property
    def opening(self) -> tuple[tuple[CompositorEffect, FromFile, Operator], ...]:
        """Effects opened from files with their sources and per-row commands, the drop handler's operators."""

        def command(row: CompositorEffect, opened: FromFile) -> Operator:
            return Operator(key=f"add_{row.kind}", invoke=OpenFiles(extensions=lambda _: opened.extensions()), run=partial(self.open_effect, row, opened.of))

        return tuple((row, opened, command(row, opened)) for row in self.catalog.rows for opened in (row.source,) if isinstance(opened, FromFile))

    @cached_property
    def moving(self) -> Operator[Shift]:
        """Command moving an entry one step or into its rank."""
        return Operator.of(Shift)(self.move_effect)

    @cached_property
    def removing(self) -> Operator[Named]:
        """Command removing an owned entry."""
        return Operator.of(Named)(self.remove_effect)

    @cached_property
    def resetting(self) -> Operator[Named]:
        """Command resetting an entry to its source record and interface defaults."""
        return Operator.of(Named, icon="LOOP_BACK")(self.reset_effect)

    @cached_property
    def menu(self) -> Menu:
        """Add menu of every effect in rank order, one submenu per phase, one flat list for a single phase."""
        openers = {row.kind: operator for row, _, operator in self.opening}
        buttons = tuple(
            (self.catalog.phase(row).key, OperatorButton(target=openers.get(row.kind, OperatorCall(self.adding, {"kind": row.kind})), keywords={"text": row.title})) for row in self.catalog.rows
        )
        return Menu(key=self.adding.key, description=self.adding.description, body=Submenus(entries=buttons, search=True))

    def add_effect(self, call: Call[Choice]) -> Outcome[OperatorResult]:
        """Add the chosen effect at its rank."""
        return (
            context_member(call.context, bpy.types.Scene)
            .map(lambda scene: (scene, len(scene.compositor_effects)))
            .bind(
                lambda held: self.catalog.offering(call.properties.kind).bind(
                    lambda row: (
                        row
                        .seeded(held[0])
                        .bind(lambda record: self.catalog.placed(call.addon, held[0], row, Entry(record)))
                        .map(lambda entry: Finished() if len(held[0].compositor_effects) > held[1] else Cancelled(reason=f"{entry.name} holds the rank of {row.title}"))
                    )
                )
            )
        )

    def open_effect(self, row: CompositorEffect, of: Callable[[str], CompositorRecord], call: Call) -> Outcome[OperatorResult]:
        """Add the effect at its rank, one entry per chosen file."""
        records = tuple(of(str(path)) for path in call.paths)
        return context_member(call.context, bpy.types.Scene).bind(lambda scene: accumulated(self.catalog.placed(call.addon, scene, row, Entry(record)) for record in records)).map(lambda _: Finished())

    def reset_effect(self, call: Call[Named]) -> Outcome[OperatorResult]:
        """Reset effect to defaults."""
        return (
            context_member(call.context, bpy.types.Scene)
            .bind(
                lambda scene: self.catalog.found(call.addon, scene, call.properties.name).bind(
                    lambda held: defaulted(call.addon, held.entry).bind(
                        lambda reset: held.row.seeded(scene).bind(lambda effect: held.row.write(call.addon, scene, held.entry, Entry(effect))).map(lambda changed: changed | reset)
                    )
                )
            )
            .map(lambda changed: Finished() if changed else Cancelled(reason=f"{call.properties.name} holds defaults"))
        )

    def move_effect(self, call: Call[Shift]) -> Outcome[OperatorResult]:
        """Move effect up, down, or to processing order."""
        return (
            context_member(call.context, bpy.types.Scene)
            .bind(lambda scene: self.catalog.moved(call.addon, scene, call.properties.name, option.of_optional(Toward.__members__.get(call.properties.toward))))
            .map(lambda changed: Finished() if changed else Cancelled(reason=f"{call.properties.name} holds requested position"))
        )

    def remove_effect(self, call: Call[Named]) -> Outcome[OperatorResult]:
        """Remove compositor effect."""
        return context_member(call.context, bpy.types.Scene).bind(lambda scene: self.catalog.removed(call.addon, scene, call.properties.name)).map(lambda _: Finished())

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Registers commands, the Add menu and supported file drops."""
        spaces: frozenset[rna_enums.SpaceTypeItems] = frozenset({"NODE_EDITOR", "IMAGE_EDITOR"})
        return (
            self.moving,
            self.removing,
            self.resetting,
            self.adding,
            self.menu,
            Append(target=SCENE_MT_add_compositor_effect, rows=(Opens(target=PopupTarget.menu(self.menu.key), keywords={"icon": TREE_ICON}),)),
            *(operator for _, _, operator in self.opening),
            *(FileHandler(key=row.kind, label=row.title, extensions=opened.extensions(), importing=operator, drop=spaces) for row, opened, operator in self.opening),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Choice", "EffectCommands", "Shift"]
