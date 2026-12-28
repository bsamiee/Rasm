"""Layer stack editor, registrations, and preset listings."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from contextvars import ContextVar
from functools import cached_property, partial
from types import GenericAlias, MappingProxyType
from typing import Annotated, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import Block, seq
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall, PopupTarget
from rasm.addons.operators.operator import OperatorType
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.forms import PropertyCallbacks, Update
from rasm.addons.settings.presets import Preset
from rasm.compositing.effects.inputs import captured, input_sockets, interface_input
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.presets import Valued
from rasm.compositing.effects.records import Entry
from rasm.compositing.panels.effects import node_editors
from rasm.compositing.panels.layer_commands import add_effect_to_layer, add_mask, edit_layer, LAYER_SOURCES, new_stack, operators, select_output, STACK_COMMANDS
from rasm.compositing.stacks import documents
from rasm.compositing.stacks.layers import Edit, EFFECTS, LayerStack, OWNERSHIP, StackLayer, StackTarget, TITLE
from rasm.compositing.stacks.registration import LayerStacks
from rasm.compositing.stacks.store import LayerRow, LayerStackService, Selection
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.enums import IconedItem
from rasm.datablocks.rna.structs import BpyStruct, context_member, owning_id
from rasm.datablocks.rna.writes import written
from rasm.editors.elements.menus import Dropdown, Menu, Submenus
from rasm.editors.elements.panels import Panel
from rasm.editors.icons import icon_value
from rasm.editors.layout.buttons import Opens, operator_button, OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.galleries import Gallery
from rasm.editors.layout.lists.items import ItemList
from rasm.editors.layout.members import Member
from rasm.editors.layout.presets import Listing
from rasm.editors.layout.rows import Layout, realized, RowContent, RowDraw
from rasm.editors.layout.sections import Section
from rasm.editors.theme import CLEAR
from rasm.image_data.color.management import display_view
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.trees.ownership import owned
from rasm.rasters.color import processors
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.documents import Document
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.render.delivery.exports import Layering

# --- [VALUES] ---------------------------------------------------------------------------

ADD_LAYER_KEY: Final[Identifier] = "add_layer"
ADD_EFFECT_KEY: Final[Identifier] = "layer_effect_add"
SPECIALS_KEY: Final[Identifier] = f"{OWNERSHIP.key}_specials"
UNPICKED: Final = "NONE"

# --- [TYPES] ----------------------------------------------------------------------------

type Listed = Listing[Valued[LayerStack]] | Listing[Valued[StackLayer]] | Listing[Valued[Entry]]


class StackLook(bpy.types.PropertyGroup):
    """Stack preset the scene's head stack takes, its effects mixed by Strength."""

    look: Annotated[str, bpy.props.EnumProperty(name="Stack Look", description="Stack preset the head stack takes", items=())]
    strength: Annotated[int, bpy.props.IntProperty(name="Strength", description="Share each preset effect mixes over its input, in percent", subtype="PERCENTAGE", min=0, max=200, default=100)]


class LayerStackEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Controls for editing layer stacks, applying presets, and exporting layered documents."""

    stacks: LayerStacks
    before: Option[CompositorEffect] = NOTHING
    looks: Mapping[str, Valued[LayerStack]] = MappingProxyType({})
    view: Callable[[Addon, bpy.types.Scene], Outcome[Option[DisplayView]]] = lambda _addon, _scene: Ok(NOTHING)
    tile: Option[Callable[[Addon, bpy.types.Scene, str, Valued[LayerStack]], Option[int]]] = NOTHING

    # --- [DECLARATIONS]

    def build_preset[S: msgspec.Struct](self, key: Identifier, structure: type[S], stock: Mapping[str, Valued[S]] = MappingProxyType({})) -> Preset[Valued[S]]:
        """Presets of one generic structure over the offered records, with its input values."""
        return Preset(key=key, decoder=msgspec.json.Decoder(GenericAlias(Valued, (GenericAlias(structure, (self.stacks.rows.form,)),))), stock=stock)

    @cached_property
    def accepted(self) -> tuple[CompositorEffect, ...]:
        """Effects a layer accepts in rank order."""
        return self.before.map(self.stacks.rows.rank).map(lambda limit: tuple(row for row in self.stacks.rows.rows if self.stacks.rows.rank(row) < limit)).default_value(self.stacks.rows.rows)

    @cached_property
    def operating(self) -> Resource[Mapping[object, OperatorType]]:
        """Mapping of every stack command an extension registers, built once per extension."""
        return Resource[Mapping[object, OperatorType]](made=lambda addon: nullcontext(operators(addon, self.stacks.bound, self.accepted)))

    @cached_property
    def preset(self) -> Preset[Valued[LayerStack]]:
        """Stack presets with their input values over the stock looks."""
        return self.build_preset(OWNERSHIP.key, LayerStack, self.looks)

    @cached_property
    def layer_preset(self) -> Preset[Valued[StackLayer]]:
        """Presets of one layer with its input values."""
        return self.build_preset(f"{OWNERSHIP.key}_layer", StackLayer)

    @cached_property
    def entry_preset(self) -> Preset[Valued[Entry]]:
        """Presets of one effect with its blend and input values."""
        return self.build_preset(f"{OWNERSHIP.key}_entry", Entry)

    # --- [LOOKS]

    @cached_property
    def picking_guard(self) -> ContextVar[bool]:
        """Re-entrancy guard for look updates."""
        return ContextVar(f"{OWNERSHIP.key}_picking", default=False)

    @cached_property
    def looking(self) -> Attachment[StackLook]:
        """Scene pick of a stack preset and its strength."""
        return Attachment(
            key=f"{OWNERSHIP.key}_look", form=StackLook, owner=bpy.types.Scene, callbacks=lambda addon: {"look": PropertyCallbacks(items=partial(self.offered, addon))}, update=self.picking
        )

    @property
    def look(self) -> Layout:
        """Gallery of the stack presets the scene pick takes, then its strength slider."""
        return Layout(rows=(Gallery(target=Member(root=self.looking, path=("look",))), Property(target=Member(root=self.looking, path=("strength",)), keywords={"slider": True})))

    def offered(self, addon: Addon, owner: StackLook, _context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
        """Item rows of the unpicked state under the clear icon, then the stack presets."""
        preset = self.preset
        sources = preset.listed(addon)
        scene = owning_id(owner, bpy.types.Scene)

        def icon(stem: str) -> int:
            return self.tile.bind(lambda tile: scene.bind(lambda held: preset.read(sources[stem]).to_option().bind(lambda read: tile(addon, held, stem, read)))).default_value(0)

        return tuple(
            (stem, name, description, held if isinstance(held, int) else icon(stem), number)
            for stem, name, description, held, number in preset.entries(
                sources,
                prefix=(
                    (UNPICKED, "None", "Head stack as it stands, no preset written over it", icon_value(addon, Some("X")).default_value(NOTHING).map(lambda value: value(CLEAR)).default_value(0), 0),
                ),
            )
        )

    def applied_look(self, addon: Addon, context: bpy.types.Context, key: str, strength: int, /) -> Outcome[bool]:
        """Applies a saved look and writes its scene selection inside the caller's undo boundary."""

        def applied(scene: bpy.types.Scene) -> Outcome[bool]:
            def selected(pick: StackLook, *, changed: bool) -> Outcome[bool]:
                with ExitStack() as scope:
                    scope.callback(self.picking_guard.reset, self.picking_guard.set(True))
                    return accumulated((written(pick, ("look",), key), written(pick, ("strength",), strength))).map(lambda fields: changed or any(field.is_some() for field in fields))

            desired = Ok(False) if key == UNPICKED else combined(self.stacks.bound(addon), self.preset.loaded(addon, key)).bind(lambda stack, preset: stack.looked(scene, preset, strength, context))
            return combined(desired, self.looking.read(addon, scene)).bind(lambda changed, pick: selected(pick, changed=changed))

        return context_member(context, bpy.types.Scene).bind(applied)

    @contextmanager
    def picking(self, addon: Addon) -> Generator[Update]:
        """Holds the deferred preset write a pick or strength change queues."""

        def applied(scene: bpy.types.Scene, pick: StackLook, stacking: LayerStackService) -> Outcome[Option[str]]:
            return (
                Ok(NOTHING)
                if pick.look == UNPICKED
                else self.preset
                .loaded(addon, pick.look)
                .bind(lambda preset: stacking.looked(scene, preset, pick.strength, bpy.context))
                .map(lambda wrote: Some(f"Look {bpy.path.display_name(pick.look)}") if wrote else NOTHING)
            )

        def write(handle: IdReference[bpy.types.Scene]) -> Outcome[Option[str]]:
            return handle.resolve().bind(lambda scene: combined(self.looking.read(addon, scene), self.stacks.bound(addon)).bind(partial(applied, scene)))

        with addon.scheduler.deferred(write) as deferred:
            yield lambda owner, _context: None if self.picking_guard.get() else owning_id(owner, bpy.types.Scene).map(lambda scene: deferred(IdReference.of(scene))).to_optional()

    # --- [DOCUMENTS]

    @cached_property
    def layering(self) -> Layering:
        """Layered document export of the head stack at a saved frame."""
        return Layering(key=OWNERSHIP.key, document=self.document)

    def document(self, addon: Addon, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
        """Layered document of the scene's head stack at a saved frame, formed through the stack view, else the scene's."""
        return combined(self.stacks.bound(addon), self.view(addon, scene), processors.called(PyOpenColorIO.GetCurrentConfig, frame.path)).bind(
            lambda stacking, view, config: documents.document(stacking, config, view.default_with(lambda: display_view(scene)), scene, frame, depth)
        )

    # --- [CONTROLS]

    def menus(self, operators: Mapping[object, OperatorType]) -> tuple[Menu, ...]:
        """Menus adding a layer source, appending an accepted effect, and stack commands beside layer rows."""
        effects = tuple(
            (self.stacks.rows.phase(row).key, OperatorButton(target=OperatorCall(operators[add_effect_to_layer], {"kind": row.kind}), keywords={"text": row.title})) for row in self.accepted
        )
        return (
            Menu(key=ADD_LAYER_KEY, description="Add layer source to stack", body=Dropdown(entries=tuple(OperatorButton(target=operators[body]) for body in LAYER_SOURCES))),
            Menu(key=ADD_EFFECT_KEY, title=Some("Add Effect"), description="Add effect to selected layer", body=Submenus(entries=effects, search=True)),
            Menu(key=SPECIALS_KEY, description="Stack and layer commands beside the layer rows", body=Dropdown(entries=tuple(OperatorButton(target=operators[body]) for body in STACK_COMMANDS))),
        )

    def preset_listings(self, stacking: LayerStackService) -> tuple[Listing[Valued[LayerStack]], Listing[Valued[StackLayer]], Listing[Valued[Entry]]]:
        """Stack, active layer, and last effect preset listings."""

        def applied(context: bpy.types.Context, value: Valued[LayerStack] | Valued[StackLayer] | Valued[Entry]) -> Outcome[OperatorResult]:
            return stacking.applied(context, value).map(lambda wrote: Finished() if wrote else Cancelled(reason="Stack matches preset"))

        def matched[T](read: Callable[[bpy.types.Context], Outcome[Valued[T]]], context: bpy.types.Context, values: tuple[Valued[T], ...]) -> Outcome[tuple[bool, ...]]:
            def equal(held: Valued[T], value: Valued[T]) -> bool:
                return held.structure == value.structure and value.rebased(held.prefix).map(lambda rebased_vals: rebased_vals == held.values).default_value(value=True)

            return read(context).map(lambda held: tuple(equal(held, value) for value in values))

        def valued_item[T](pick: Callable[[Selection], Outcome[tuple[T, Identifier]]], context: bpy.types.Context) -> Outcome[Valued[T]]:
            return stacking.selected(context).bind(
                lambda held: pick(held).bind(lambda found: captured(stacking.addon, held.entry, found[1]).map(lambda values: Valued(found[0], values=values, prefix=found[1])))
            )

        def last(held: Selection) -> Outcome[tuple[Entry, Identifier]]:
            return held.layer.bind(
                lambda found: Block.of_seq(tuple(zip(found.effects, found.places))[-1:]).try_head().to_result_with(partial(Fault.of, Reason.ABSENT, found.name, member=item_key(EFFECTS)))
            )

        stack = partial(valued_item, lambda held: Ok((held.record, "")))
        layer = partial(valued_item, lambda held: held.layer.map(lambda found: (found, found.key)))
        effect = partial(valued_item, last)
        return (
            Listing(preset=self.preset, current=stack, matches=partial(matched, stack), applied=applied),
            Listing(preset=self.layer_preset, current=layer, matches=partial(matched, layer), applied=applied),
            Listing(preset=self.entry_preset, current=effect, matches=partial(matched, effect), applied=applied),
        )

    # --- [SECTIONS]

    def section(self, header: tuple[RowContent, ...] = ()) -> Section:
        """Returns the editor section under header rows, presets first."""
        return Section(key=OWNERSHIP.key, header=(Opens(target=PopupTarget.panel(self.presets.key), keywords={"text": ""}, icon=Some("PRESET")), *header), rows=(self,), opened=True)

    @cached_property
    def presets(self) -> Section:
        """Section of stack, layer, and effect preset listings, the popover the editor header opens."""
        return Section(
            key=f"{OWNERSHIP.key}_presets",
            description=f"Apply, add, or import {TITLE.lower()}, layer, and effect presets",
            rows=(Layout(builder=Some(lambda addon: self.presets_drawn(addon).map(lambda draw: (draw,))), prerequisites=(self,)),),
        )

    # --- [DRAWING]

    def presets_drawn(self, addon: Addon) -> Outcome[RowDraw]:
        """Returns the preset listing draws of each held stack, layer, or effect."""

        def listed(stacking: LayerStackService) -> Outcome[RowDraw]:
            listings = self.preset_listings(stacking)
            creating = self.operating[addon][new_stack]
            return accumulated(listing.drawn(addon) for listing in listings).map(lambda draws: partial(draw_presets, stacking, creating, tuple(zip(listings, draws))))

        return self.stacks.bound(addon).bind(listed)

    def drawn(self, addon: Addon) -> Outcome[RowDraw]:
        """Returns the draw of the layer list, then the selected layer's source, inputs, node editors, and effect panels."""
        return self.stacks.bound(addon).bind(
            lambda stacking: combined(self.layer_list(stacking).drawn(addon), realized((Opens(target=PopupTarget.menu(ADD_EFFECT_KEY), icon=Some("ADD")),), addon)).map(
                partial(partial, self.editor_drawn, stacking)
            )
        )

    def layer_list(self, stacking: LayerStackService) -> ItemList[bpy.types.PropertyGroup, LayerRow]:
        """Layer list top first with visibility, solo, and matte columns and edit side buttons."""

        def pressing(edit: Edit, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
            stacking.addon.log.faults(stacking.selected(context).bind(lambda held: self.draw_edit_button(layout, stacking.addon, edit, StackTarget(layer=held.active))))

        def spaced(layout: bpy.types.UILayout, _holder: BpyStruct, _context: bpy.types.Context) -> None:
            layout.separator(type="SPACE")

        def toggles(layout: bpy.types.UILayout, holder: BpyStruct, _context: bpy.types.Context) -> None:
            layout.prop(holder, "visible", text="", icon="HIDE_OFF", toggle=1)
            layout.prop(holder, "solo", text="", icon="SOLO_ON", toggle=1)
            layout.prop(holder, "matte", text="", icon="MOD_MASK", toggle=1)

        return ItemList(
            key=f"{OWNERSHIP.key}_layers",
            collection=Member(
                root=bpy.types.NodeTree,
                path=(stacking.layer_rows.name, "layers"),
                reach=Some(lambda context: context_member(context, bpy.types.Scene).to_option().bind(lambda scene: stacking.head(scene).to_option()).map(lambda held: held[1])),
            ),
            active=Some(Member(root=bpy.types.Screen, path=(stacking.view.name, "active"), reach=Some(lambda context: option.of_optional(context.screen)))),
            cells=(toggles,),
            keywords={"sort_reverse": True},
            side=(
                Opens(target=PopupTarget.menu(ADD_LAYER_KEY), keywords={"text": ""}, icon=Some("ADD")),
                partial(pressing, Edit.REMOVE),
                spaced,
                Opens(target=PopupTarget.menu(SPECIALS_KEY), keywords={"text": ""}, icon=Some("DOWNARROW_HLT")),
                spaced,
                *(partial(pressing, edit) for edit in (Edit.DUPLICATE, Edit.UP, Edit.DOWN, Edit.RESET)),
            ),
            absent=(OperatorButton(target=self.operating[stacking.addon][new_stack]),),
            move=Some(stacking.moved),
        )

    def draw_edit_button(self, layout: bpy.types.UILayout, addon: Addon, edit: Edit, target: StackTarget) -> Outcome[None]:
        """Draws the icon button of one edit over a target."""
        return operator_button(layout, addon, OperatorCall(self.operating[addon][edit_layer], {**msgspec.to_builtins(target), "action": edit.name}), {"text": "", "icon": edit.value})

    def editor_drawn(self, stacking: LayerStackService, listing: RowDraw, adding: RowDraw, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws the layer list top first, then the selected layer's source, inputs, node editors, and effect panels."""
        addon = stacking.addon
        operators = self.operating[addon]

        def edits_row(target_layout: bpy.types.UILayout, target: StackTarget) -> None:
            line = target_layout.row(align=True)
            seq.iter(addon.log.faults)(self.draw_edit_button(line, addon, edit, target) for edit in Edit)

        def mask(target_layout: bpy.types.UILayout, target: StackTarget) -> None:
            masking = operators[add_mask]
            addon.log.faults(operator_button(target_layout, addon, OperatorCall(masking, msgspec.to_builtins(target)), {"text": masking.title, "icon": "MOD_MASK"}))

        def detail(held: Selection, layer: StackLayer) -> None:
            nodes, sockets, places = owned(held.tree, addon.manifest.id), input_sockets(InterfaceKeys.of(held.tree, addon.manifest.id)), layer.places

            def widgets(target_layout: bpy.types.UILayout, prefix: Identifier, inner: tuple[Identifier, ...]) -> None:
                def shown(key: Identifier) -> bool:
                    return key.startswith(f"{prefix}_") and not any(key.startswith(f"{nested}_") for nested in inner)

                node_editors(target_layout, (node for key, node in nodes.items() if shown(key)))
                seq.iter(addon.log.faults)(
                    interface_input(held.entry, socket.identifier).map(lambda owner: target_layout.prop(owner, "value"))
                    for key, socket in sockets.items()
                    if shown(key) and not socket.hide_in_modifier
                )

            def effected(call: tuple[StackTarget, Identifier, Entry]) -> None:
                at, place, entry = call
                header, body = layout.panel(f"{place}_{held.tree.session_uid}", default_closed=False)
                header.label(text=label(type(entry.record).__name__))
                edits_row(header, at)
                match body:
                    case bpy.types.UILayout() as inner:
                        widgets(inner, place, ())
                        mask(inner, at)
                        seq.iter(partial(edits_row, inner))(msgspec.structs.replace(at, mask=index) for index in range(entry.blend.masks))
                    case None:
                        pass

            at = StackTarget(layer=held.active)
            match nodes.get(layer.node):
                case bpy.types.Node() as source:
                    source.draw_buttons_ext(context, layout)
                    layout.template_node_inputs(source)
                    outputs = layout.row(align=True)
                    select = operators[select_output]
                    seq.iter(addon.log.faults)(
                        operator_button(outputs, addon, OperatorCall(select, {"layer": at.layer, "output": output.name}), {"text": output.name, "translate": False})
                        for output in source.outputs
                        if output.enabled
                    )
                case None:
                    pass
            widgets(layout, layer.key, places)
            buttons = layout.row(align=True)
            mask(buttons, at)
            addon.log.faults(self.draw_edit_button(buttons, addon, Edit.RESET, at))
            seq.iter(partial(edits_row, layout))(msgspec.structs.replace(at, mask=index) for index in range(layer.blend.masks))
            seq.iter(effected)((msgspec.structs.replace(at, entry=index), place, entry) for index, (place, entry) in enumerate(zip(places, layer.effects)))

        listing(layout, holder, context)

        match stacking.selected(context):
            case Ok(Selection(layer=Ok(layer)) as held):
                detail(held, layer)
                adding(layout, holder, context)
            case _:
                pass

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Native stacks and editor command bindings."""
        return self.stacks, self.operating

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Registers stack editor controls, listings, and menus."""
        operators = self.operating[addon]
        return self.stacks.bound(addon).map(lambda stacking: (*operators.values(), *self.menus(operators), *self.preset_listings(stacking), self.layer_list(stacking), Panel(section=self.presets)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def draw_presets(stacking: LayerStackService, creating: OperatorType, listings: tuple[tuple[Listed, RowDraw], ...], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
    """Draws the preset listing of each held stack, layer, or effect, or New Stack when no stack exists."""
    stacking.addon.log.faults(
        context_member(context, bpy.types.Scene)
        .bind(stacking.head)
        .map(lambda _: None)
        .or_else_with(lambda _: operator_button(layout, stacking.addon, OperatorCall(creating), {"text": creating.title}))
    )
    seq.iter(lambda draw: draw(layout, holder, context))(draw for listing, draw in listings if listing.current(context).is_ok())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LayerStackEditor", "StackLook"]
