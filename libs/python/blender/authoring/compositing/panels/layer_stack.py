"""Editor of the layer stacks of a scene, with their presets, looks and layered documents."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from contextvars import ContextVar
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Content, Layout
from rasm.addons.layout.presets import PresetList
from rasm.addons.layout.properties import DataPath, icon_view, Property
from rasm.addons.lists import UIList
from rasm.addons.menus import Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Draw
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import PropertyCallbacks, UpdateCallback
from rasm.addons.settings.presets import Preset
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.compositing.panels.effects import draw_inputs
from rasm.compositing.panels.layer_commands import Edit, LayerCommands, selected_layer
from rasm.compositing.stacks import documents
from rasm.compositing.stacks.layers import duplicated, LayerStack, OWNERSHIP, StackLayer, StackPlace
from rasm.compositing.stacks.looks import LastLook, Look, SceneLook
from rasm.compositing.stacks.store import PlacedStack, SceneStacks
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.enums import EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member, owning_id, RnaCollection
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import display_view
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.trees.keys import GroupUser, KeyedTree, runtime_properties
from rasm.rasters.color.processors import ocio_call
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.documents import Document
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import commit
from rasm.render.compositor_effects import Enabled
from rasm.render.delivery.exports import Layering

# --- [VALUES] ---------------------------------------------------------------------------

UNPICKED: Final = "NONE"

# --- [TYPES] ----------------------------------------------------------------------------

type Listings = tuple[PresetList[Look[SceneLook]], PresetList[Look[StackLayer]], PresetList[Look[Entry]]]


class StackLook(bpy.types.PropertyGroup):
    """Look a scene takes, its effects mixed by Strength."""

    look: Annotated[str, bpy.props.EnumProperty(name="Look", description="Look the scene takes, as layers and as effects on the finished picture", items=())]
    strength: Annotated[int, bpy.props.IntProperty(name="Strength", description="Share of its opacity each effect of the look gets, in percent", subtype="PERCENTAGE", min=0, max=200, default=100)]


class LayerStackEditor(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Controls of the layer stack that runs in a scene: its layers, their effects and masks, presets, looks and layered documents.

    A layer takes the effects that rank ahead of the one that forms the picture, and a look holds those behind it beside its layers.
    `view` is the view the stack is shown through, and `tile` the picture of a look.
    """

    commands: EffectCommands
    looks: Mapping[str, Look[SceneLook]] = MappingProxyType({})
    view: Callable[[Addon, bpy.types.Scene], Outcome[Option[DisplayView]]] = lambda _addon, _scene: Ok(NOTHING)
    tile: Callable[[Addon, bpy.types.Scene, str, Look[SceneLook]], Option[int]] | None = None

    @cached_property
    def layers(self) -> LayerCommands:
        """Commands of the stacks, their effects those a final render runs as well."""
        catalog, closing = self.commands.catalog, self.commands.catalog.closing_rank
        fits = (row for row in catalog.offers.values() if closing is None or row.rank < closing)
        return LayerCommands(commands=self.commands, accepted=tuple(row for row in fits if row.effect.enables == frozenset(Enabled)))

    def stacks(self, addon: Addon, scene: bpy.types.Scene, /) -> SceneStacks:
        """Returns the layer stacks of a scene."""
        return SceneStacks(self.commands.on(addon, scene))

    def running(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[PlacedStack]:
        """Returns the stack that runs in the context scene."""
        return context_member(context, bpy.types.Scene).bind(lambda scene: self.stacks(addon, scene).find())

    # --- [PRESETS]

    @cached_property
    def preset(self) -> Preset[Look[SceneLook]]:
        """Looks a person saved, over the ones that come with the extension."""
        return self._preset(OWNERSHIP.key, SceneLook, self.looks)

    @cached_property
    def listings(self) -> Listings:
        """Presets of the look, of the selected layer, and of the last effect in it, one that is applied going on top of the others."""

        def layered(stack: PlacedStack, content: StackLayer) -> Outcome[bool]:
            return selected_layer(stack).bind(lambda layer: stack.change(lambda held: Ok(held.replaced(StackPlace(layer.key), msgspec.structs.replace(duplicated(content), key=layer.key)))))

        def effected(stack: PlacedStack, content: Entry) -> Outcome[bool]:
            return selected_layer(stack).bind(lambda layer: stack.change(lambda held: held.added(StackPlace(layer.key), duplicated(content))))

        def layer_of(stack: PlacedStack) -> Outcome[StackLayer]:
            return combined(selected_layer(stack), stack.read()).bind(lambda layer, held: held.layer(layer.key))

        def last_of(stack: PlacedStack) -> Outcome[Entry]:
            return selected_layer(stack).bind(lambda layer: stack.effect(layer.effects[-1].key if layer.effects else "")).bind(PlacedEffect.read)

        def listed[T: SceneLook | StackLayer | Entry](
            preset: Preset[Look[T]],
            read: Callable[[Addon, bpy.types.Context], Outcome[T]],
            apply: Callable[[Addon, bpy.types.Context, T], Outcome[bool]],
            matches: Callable[[Addon, bpy.types.Context, tuple[Look[T], ...]], Outcome[tuple[bool, ...]]] | None = None,
        ) -> PresetList[Look[T]]:
            def matching(addon: Addon, context: bpy.types.Context, looks: tuple[Look[T], ...]) -> Outcome[tuple[bool, ...]]:
                return read(addon, context).bind(lambda held: accumulated(look.matches(held) for look in looks))

            def applied(addon: Addon, context: bpy.types.Context, look: Look[T]) -> Outcome[OperatorResult]:
                with ExitStack() as rollback:
                    wrote = commit(look.opened(scope=rollback).bind(partial(apply, addon, context)), rollback)
                return wrote.map(lambda changed: Finished() if changed else Cancelled(reason="Stack matches preset"))

            return PresetList(preset=preset, current=lambda addon, context: read(addon, context).map(Look.of).bind(Look.packed), apply=applied, matches=matching if matches is None else matches)

        def looking(addon: Addon, context: bpy.types.Context, looks: tuple[Look[SceneLook], ...]) -> Outcome[tuple[bool, ...]]:
            def compared(scene: bpy.types.Scene, held: SceneLook) -> Outcome[tuple[bool, ...]]:
                effects = self.commands.on(addon, scene)
                return accumulated(look.matches(held.within(look.content, effects)) for look in looks)

            return combined(context_member(context, bpy.types.Scene), self._finish(addon, context)).bind(compared)

        return (
            listed(self.preset, self.kept, lambda addon, context, held: context_member(context, bpy.types.Scene).bind(lambda scene: held.take(self.commands.on(addon, scene))), looking),
            listed(
                self._preset(f"{OWNERSHIP.key}_layer", StackLayer),
                lambda addon, context: self.running(addon, context).bind(layer_of),
                lambda addon, context, held: self.running(addon, context).bind(lambda stack: layered(stack, held)),
            ),
            listed(
                self._preset(f"{OWNERSHIP.key}_entry", Entry),
                lambda addon, context: self.running(addon, context).bind(last_of),
                lambda addon, context, held: self.running(addon, context).bind(lambda stack: effected(stack, held)),
            ),
        )

    def kept(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[SceneLook]:
        """Reads the look of the context scene: its layers, the effects its last look brought, and those on the finished picture, which no layer can hold.

        Returns:
            The look, or a fault for a scene with none of these.
        """
        catalog = self.commands.catalog

        def held(finish: SceneLook) -> SceneLook:
            effects = {name: entry for name, entry in finish.effects.items() if name not in finish.last.aside and (name in finish.last.brought or catalog.reads_display(entry.kind))}
            return msgspec.structs.replace(finish, effects=effects, last=LastLook())

        looked = self._finish(addon, context).map(held)
        return looked.filter_with(lambda look: look.stack is not None or bool(look.effects), lambda _: Fault.of(Reason.ABSENT, context.scene, member="a layer or an effect on the finished picture"))

    def _finish(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[SceneLook]:
        return context_member(context, bpy.types.Scene).bind(lambda scene: SceneLook.read(self.commands.on(addon, scene)))

    def _preset[T: SceneLook | StackLayer | Entry](self, key: Identifier, content: type[T], stock: Mapping[str, Look[T]] = MappingProxyType({})) -> Preset[Look[T]]:
        return Preset(key=key, decoder=Look.decoder(self.commands.catalog, content), stock=stock)

    # --- [LOOKS]

    @cached_property
    def looking(self) -> Attachment[StackLook]:
        """Look a person picked for a scene, and its strength."""
        return Attachment(
            key=f"{OWNERSHIP.key}_look", form=StackLook, owner=bpy.types.Scene, callbacks=lambda addon: {"look": PropertyCallbacks(items=partial(self._offered, addon))}, update=self._picking
        )

    @property
    def look(self) -> Layout:
        """Gallery of the looks, then the strength of the one picked."""
        return Layout(Property(DataPath(self.looking, "look"), draw=icon_view), Property(DataPath(self.looking, "strength"), slider=True))

    def pick(self, addon: Addon, scene: bpy.types.Scene, key: str, strength: int, /) -> Outcome[bool]:
        """Shows which look a scene took, without applying it."""

        def picked(held: StackLook) -> Outcome[bool]:
            with ExitStack() as scope:
                scope.callback(self._guard.reset, self._guard.set(True))
                return write(held, {"look": key, "strength": strength}).map(bool)

        return self.looking.read(addon, scene).bind(picked)

    def apply_look(self, addon: Addon, scene: bpy.types.Scene, key: str, strength: int = 100, /) -> Outcome[bool]:
        """Gives a scene a look at a strength in percent, and shows it as the one picked."""
        applied = self._applied(addon, scene, key, strength)
        return applied.bind(lambda changed: self.pick(addon, scene, key, strength).map(lambda picked: changed or picked))

    @cached_property
    def _guard(self) -> ContextVar[bool]:
        return ContextVar(f"{OWNERSHIP.key}_picking", default=False)

    def _offered(self, addon: Addon, owner: StackLook, _context: bpy.types.Context | None) -> tuple[EnumItem | EnumItem[int], ...]:
        scene = owning_id(owner, bpy.types.Scene).to_optional()

        def icon(stem: str, read: Outcome[Look[SceneLook]]) -> int:
            tile = self.tile
            return 0 if tile is None or scene is None else read.to_option().bind(lambda look: tile(addon, scene, stem, look)).default_value(0)

        unpicked = (UNPICKED, "None", "Layers and effects as they stand, with no look over them", "X", 0)
        return (unpicked, *((stem, name, description, icon(stem, read), number) for (stem, name, description, _, number), read, _ in self.preset.entries(addon)))

    def _applied(self, addon: Addon, scene: bpy.types.Scene, key: str, strength: int, /) -> Outcome[bool]:
        if key == UNPICKED:
            return Ok(False)
        with ExitStack() as rollback:
            opened = self.preset.loaded(addon, key).bind(lambda look: look.opened(scope=rollback))
            return commit(opened.bind(lambda content: content.mixed(strength / 100).take(self.commands.on(addon, scene), scope=rollback)), rollback)

    @contextmanager
    def _picking(self, addon: Addon) -> Generator[UpdateCallback]:
        def applied(handle: IdReference[bpy.types.Scene]) -> Outcome[Option[str]]:
            def given(scene: bpy.types.Scene, held: StackLook) -> Outcome[Option[str]]:
                return self._applied(addon, scene, held.look, held.strength).map(lambda wrote: Some(f"Look {bpy.path.display_name(held.look)}") if wrote else NOTHING)

            return handle.resolve().bind(lambda scene: self.looking.read(addon, scene).bind(partial(given, scene)))

        with addon.scheduler.deferred(applied) as deferred:
            yield lambda owner, _context: None if self._guard.get() else owning_id(owner, bpy.types.Scene).map(lambda scene: deferred(IdReference.of(scene))).to_optional()

    # --- [DOCUMENTS]

    @cached_property
    def layering(self) -> Layering:
        """Layered document of the stack at a saved frame."""
        return Layering(key=OWNERSHIP.key, document=self._document)

    def _document(self, addon: Addon, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
        config = ocio_call(PyOpenColorIO.GetCurrentConfig, frame.path)
        return combined(self.stacks(addon, scene).find(), self.view(addon, scene), config).bind(
            lambda stack, view, held: documents.document(stack, held, view.default_with(lambda: display_view(scene)), frame, depth)
        )

    # --- [CONTROLS]

    @cached_property
    def menus(self) -> tuple[Menu, Menu, Menu]:
        """Menus that add a layer, add an effect to the selected layer, and hold the commands beside the list."""
        layers, commands = self.layers, self.layers.operators
        adding = commands[layers.add_effect_to_layer]
        sources = (layers.add_adjustment_layer, layers.add_render_pass_layer, layers.add_recombined_layer, layers.add_media, layers.add_node_layer, layers.add_nested_stack)
        stacks = (layers.new_stack, layers.duplicate_stack, layers.switch_stack, layers.edit_nested_stack, layers.copy_layer, layers.copy_all_layers, layers.clear_layers, layers.remove_stack)
        return (
            Menu(key="add_layer", description="Add layer to stack", items=tuple(Button(commands[run]) for run in sources)),
            self.commands.listed("layer_effect_add", adding.description, self.layers.accepted, lambda key: OperatorCall(adding, {"kind": key}), title="Add Effect"),
            Menu(key=f"{OWNERSHIP.key}_specials", description="Commands of the layer stacks", items=tuple(Button(commands[run]) for run in stacks)),
        )

    @cached_property
    def layer_list(self) -> UIList[bpy.types.NodeTreeInterfaceItem]:
        """Layers from the top down, each the panel of the stack's group that holds its controls."""

        def tree(addon: Addon, context: bpy.types.Context) -> Option[bpy.types.NodeTree]:
            return self.running(addon, context).bind(lambda stack: stack.group).to_option()

        def shown(_addon: Addon, _context: bpy.types.Context, _ui: bpy.types.UIList, items: RnaCollection[bpy.types.NodeTreeInterfaceItem]) -> Outcome[tuple[bool, ...]]:
            return Ok(tuple(isinstance(item, bpy.types.NodeTreeInterfacePanel) and item.parent is not None and item.parent.parent is None for item in items))

        def row(layout: bpy.types.UILayout, context: bpy.types.Context, item: BpyStruct, addon: Addon) -> None:
            def told(owner: GroupUser, held: LayerStack, panels: Mapping[str, bpy.types.NodeTreeInterfacePanel]) -> None:
                layout.prop(item, "name", text="", emboss=False)
                for layer in (layer for layer in held.layers if panels.get(layer.key) == item):
                    shows = (child.identifier for child in panels[layer.key].interface_items if isinstance(child, bpy.types.NodeTreeInterfaceSocket) and child.is_panel_toggle)
                    for visible in (found for identifier in shows for found in runtime_properties(owner, f"inputs.{identifier}").to_option().to_list()):
                        layout.prop(visible, "value", text="", icon="HIDE_OFF", toggle=1)
                    on = frozenset(edit for edit, state in ((Edit.SOLO, layer.solo), (Edit.MATTE, layer.matte is not None)) if state)
                    self._edits(StackPlace(layer.key), (Edit.SOLO, Edit.MATTE), layout, context, addon, active=on)

            for stack in self.running(addon, context).to_option().to_list():
                addon.log.faults(combined(stack.structure(), stack.panels()).map(partial(told, stack.owner)))

        def moved(addon: Addon, context: bpy.types.Context, start: int, target: int) -> Outcome[None]:
            def ordered(stack: PlacedStack, panels: Mapping[str, bpy.types.NodeTreeInterfacePanel]) -> Outcome[bool]:
                keys = {panel.index: key for key, panel in panels.items()}
                return stack.change(lambda held: held.moved(StackPlace(keys[start]), held.siblings(StackPlace("")).index(keys[target])))

            return self.running(addon, context).bind(lambda stack: stack.panels().bind(partial(ordered, stack))).map(lambda _: None)

        def pressing(edits: tuple[Edit, ...], layout: bpy.types.UILayout, context: bpy.types.Context, _holder: BpyStruct, addon: Addon) -> None:
            for layer in self.running(addon, context).bind(selected_layer).to_option().to_list():
                self._edits(StackPlace(layer.key), edits, layout, context, addon)

        adding, _, specials = self.menus
        return UIList(
            key=f"{OWNERSHIP.key}_layers",
            collection=DataPath(bpy.types.NodeTree, "interface.items_tree", owner=tree),
            active=DataPath(bpy.types.NodeTree, "interface.active_index", owner=tree),
            cells=(row,),
            side=(
                Button(adding, text="", icon="ADD"),
                partial(pressing, (Edit.REMOVE,)),
                Layout.separator("SPACE"),
                Button(specials, text="", icon="DOWNARROW_HLT"),
                Layout.separator("SPACE"),
                partial(pressing, (Edit.DUPLICATE, Edit.UP, Edit.DOWN, Edit.RESET)),
            ),
            absent=(Button(self.layers.operators[self.layers.new_stack]),),
            where=shown,
            move=moved,
            sort_reverse=True,
        )

    def _edits(self, place: StackPlace, edits: tuple[Edit, ...], layout: bpy.types.UILayout, context: bpy.types.Context, addon: Addon, /, *, active: frozenset[Edit] = frozenset()) -> None:
        for edit in edits:
            values = {"layer": place.layer, "effect": place.effect or "", "mask": place.mask or "", "action": edit.name}
            Button(OperatorCall(self.layers.operators[self.layers.edit_layer], values), text="", icon=edit.value, emboss=bool(place.effect or place.mask), depress=edit in active).draw(
                layout, context, addon
            )

    # --- [SECTIONS]

    @cached_property
    def presets(self) -> Panel:
        """Presets of the look, the selected layer and its last effect, those a scene has nothing for left out."""

        def drawn(addon: Addon) -> Outcome[tuple[Content, ...]]:
            def shown(draws: tuple[Draw[BpyStruct], ...], layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, addon: Addon) -> None:
                look, layer, effect = draws
                look(layout, context, holder, addon)
                for selected in self.running(addon, context).bind(selected_layer).to_option().to_list():
                    layer(layout, context, holder, addon)
                    if selected.effects:
                        effect(layout, context, holder, addon)

            return accumulated(listing.drawn(addon) for listing in self.listings).map(lambda draws: (partial(shown, draws),))

        description = "Apply, add, or import look, layer, and effect presets"
        return Panel(key=f"{OWNERSHIP.key}_presets", description=description, items=(Layout(build=drawn, prerequisites=(self,)),), default_closed=True)

    def panel(self, header: tuple[Content, ...] = ()) -> Panel:
        """Returns the editor as a panel, a button for the presets first in its header."""
        return Panel(key=OWNERSHIP.key, items=(self,), header=(Button(self.presets, text="", icon="PRESET"), *header))

    # --- [DRAWING]

    def drawn(self, addon: Addon) -> Outcome[Draw[BpyStruct]]:
        """Resolves the list and the button that adds an effect once."""
        return combined(self.layer_list.drawn(addon), Button(self.menus[1], icon="ADD").drawn(addon)).map(partial(partial, self._shown))

    def _shown(self, listing: Draw[BpyStruct], adding: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, addon: Addon) -> None:
        listing(layout, context, holder, addon)
        for stack in self.running(addon, context).to_option().to_list():
            for layer in selected_layer(stack).to_option().to_list():
                for keys in stack.keys.to_option().to_list():
                    self._detail(stack, layer, keys, layout, context, addon)
                    adding(layout, context, holder, addon)

    def _detail(self, stack: PlacedStack, layer: StackLayer, keys: KeyedTree, layout: bpy.types.UILayout, context: bpy.types.Context, addon: Addon) -> None:
        """Draws the source of a layer, then every control its panel holds, each effect and mask with its edits beside its title."""
        operators, source = self.layers.operators, keys.nodes.get(layer.node)
        if source is not None:
            source.draw_buttons_ext(context, layout)
            layout.template_node_inputs(source)
            outputs = layout.row(align=True)
            for output in (output for output in source.outputs if output.enabled):
                Button(OperatorCall(operators[self.layers.select_output], {"layer": layer.key, "output": output.name}), text=output.name, translate=False).draw(outputs, context, addon)

        places = {place.lead: place for place in LayerStack((layer,)).places()}
        blends = {item_key(key, Entry.blend): place for key, place in places.items() if place.mask is None}

        def header(title: bpy.types.UILayout, key: Identifier) -> None:
            if key in places:
                self._edits(places[key], (Edit.UP, Edit.DOWN, Edit.DUPLICATE, Edit.RESET, Edit.REMOVE), title, context, addon)
            if key in blends:
                place = blends[key]
                Button(OperatorCall(operators[self.layers.add_mask], {"layer": place.layer, "effect": place.effect or ""}), text="", icon="MOD_MASK").draw(title, context, addon)

        effects = {effect.key: effect for found in stack.entries().to_option().to_list() for effect in found}

        def leading(body: bpy.types.UILayout, key: Identifier) -> None:
            if key in effects:
                self.commands.fields.draw(effects[key], body, context, addon)

        for panel in keys.item(layer.key, bpy.types.NodeTreeInterfacePanel).to_option().to_list():
            draw_inputs(layout, context, keys, stack.owner, panel.interface_items, header=header, leading=leading)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The effects a layer takes, with their commands."""
        return (self.commands,)

    def declarations(self, _addon: Addon) -> Declarations:
        """Registers the commands, menus, presets and list."""
        return (*self.layers.operators.values(), *self.menus, *self.listings, self.layer_list)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
