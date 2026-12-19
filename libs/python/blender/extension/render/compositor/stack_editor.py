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

from rasm.imaging.color import processors
from rasm.imaging.color.processors import DisplayView
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.documents import Document
from rasm.imaging.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason

from ...commands.operators import Answer, Command, Done, Unchanged
from ...commands.placements import Placement, PopupKind, PopupTarget
from ...data.ids.references import Handle
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource, Subscription, UnitHandler
from ...data.rna.descriptors import written
from ...data.rna.enums import IconedItem, titled
from ...data.rna.paths import id_data, root_in, rooted, Struct
from ...data.rna.properties import Callbacks, Changed
from ...nodes.addressing import InterfaceKeys, owned
from ...nodes.interface import item_key
from ...settings.attachments import Attachment
from ...settings.presets import Preset
from ...settings.storage import Stored
from ...ui.elements.menus import Dropdown, Menu, Submenus
from ...ui.elements.panels import Panel, POPOVER
from ...ui.layout.lists import ItemList
from ...ui.layout.members import Member
from ...ui.layout.presets import Listing
from ...ui.layout.rows import Layout, Opens, operator_button, OperatorButton, Property, realized, RowContent, RowDraw
from ...ui.layout.sections import Section
from ...ui.layout.templates import Gallery
from ...ui.resources.icons import Icons
from ...ui.resources.theme import CLEAR
from ..color.spaces import viewed
from ..layers.passes import PassFlags
from ..outputs.exports import Layering
from ..outputs.framing import FrameSize
from . import stack_documents
from .catalog import OfferedEffects
from .effects import CompositorEffect, Entry
from .inputs import captured, FRAMING, input_sockets, interface_input
from .layers import Edit, EFFECTS, LayerStack, OWNERSHIP, StackLayer, StackTarget, StoredLayer, TITLE
from .recipes import Valued
from .stack_commands import add_effect_to_layer, add_mask, edit_layer, LAYER_SOURCES, new_stack, operators, select_output, STACK_COMMANDS
from .stack_graph import TermFiltering
from .stacks import LayerRow, LayerRows, LayerStackService, Selection, StackView
from .workspace import node_editors

type Listed = Listing[Valued[LayerStack]] | Listing[Valued[StackLayer]] | Listing[Valued[Entry]]

ADD_LAYER_KEY: Final[Key] = "add_layer"
ADD_EFFECT_KEY: Final[Key] = "layer_effect_add"
SPECIALS_KEY: Final[Key] = f"{OWNERSHIP.key}_specials"
UNPICKED: Final = "NONE"


class StackLook(bpy.types.PropertyGroup):
    """Stack preset the scene's head stack takes, its effects mixed by Strength."""

    look: Annotated[str, bpy.props.EnumProperty(name="Stack Look", description="Stack preset the head stack takes", items=())]
    strength: Annotated[int, bpy.props.IntProperty(name="Strength", description="Share each preset effect mixes over its input, in percent", subtype="PERCENTAGE", min=0, max=200, default=100)]


class LayerStackExtension(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Layer stacks over offered effects: presets, stack commands, menus, editor section with layer list, preset popover, scene look gallery, and layered document export."""

    # --- [STATE]

    rows: OfferedEffects
    before: Option[CompositorEffect] = NOTHING
    looks: Mapping[str, Valued[LayerStack]] = MappingProxyType({})
    filtering: Option[TermFiltering] = NOTHING
    view: Callable[[Identity, bpy.types.Scene], Outcome[Option[DisplayView]]] = lambda _identity, _scene: Ok(NOTHING)
    tile: Option[Callable[[Identity, bpy.types.Scene, str, Valued[LayerStack]], Option[int]]] = NOTHING

    # --- [DECLARATIONS]

    def build_preset[S: msgspec.Struct](self, key: Key, structure: type[S], stock: Mapping[str, Valued[S]] = MappingProxyType({})) -> Preset[Valued[S]]:
        """Presets of one generic structure over the offered records, with its input values."""
        return Preset(key=key, decoder=msgspec.json.Decoder(GenericAlias(Valued, (GenericAlias(structure, (self.rows.form,)),))), stock=stock)

    @cached_property
    def accepted(self) -> tuple[CompositorEffect, ...]:
        """Effects a layer accepts in rank order."""
        return self.before.map(self.rows.rank).map(lambda limit: tuple(row for row in self.rows.rows if self.rows.rank(row) < limit)).default_value(self.rows.rows)

    @cached_property
    def refresh(self) -> Resource[Callable[[], None]]:
        """Deferred refresh of every stack of an extension."""
        return Resource[Callable[[], None]](made=lambda identity: identity.scheduler.deferred(lambda: self.bound(identity).bind(LayerStackService.refreshed)))

    @cached_property
    def operating(self) -> Resource[Mapping[object, Command]]:
        """Mapping of every stack command an extension registers, built once per extension."""
        return Resource[Mapping[object, Command]](made=lambda identity: nullcontext(operators(identity, self.bound, self.accepted)))

    @cached_property
    def layered(self) -> Attachment[LayerRows]:
        """Layer rows on the stack group owning each layer's name, flags, and order."""
        return Attachment(key=f"{OWNERSHIP.key}_layers", form=LayerRows, owner=bpy.types.NodeTree, changed=Some(lambda identity: nullcontext(lambda _owner, _context: self.refresh[identity]())))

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

    @cached_property
    def layering(self) -> Layering:
        """Layered document export of the head stack at a saved frame."""
        return Layering(key=OWNERSHIP.key, document=self.document)

    # --- [LOOKS]

    @cached_property
    def picking_guard(self) -> ContextVar[bool]:
        """Re-entrancy guard for look updates."""
        return ContextVar(f"{OWNERSHIP.key}_picking", default=False)

    @cached_property
    def looking(self) -> Attachment[StackLook]:
        """Scene pick of a stack preset and its strength."""
        return Attachment(
            key=f"{OWNERSHIP.key}_look",
            form=StackLook,
            owner=bpy.types.Scene,
            callbacks=Some(lambda identity: nullcontext({"look": Callbacks(items=partial(self.offered, identity))})),
            changed=Some(self.picking),
        )

    @property
    def look(self) -> Layout:
        """Gallery of the stack presets the scene pick takes, then its strength slider."""
        return Layout(rows=(Gallery(target=Member(root=self.looking, path=("look",))), Property(target=Member(root=self.looking, path=("strength",)), keywords={"slider": True})))

    def offered(self, identity: Identity, owner: StackLook, _context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
        """Item rows of the unpicked state under the clear icon, then the stack presets."""
        preset = self.preset
        sources = preset.listed(identity)
        scene = id_data(bpy.types.Scene, owner)

        def icon(stem: str) -> int:
            return self.tile.bind(lambda tile: scene.bind(lambda held: preset.read(sources[stem]).to_option().bind(lambda read: tile(identity, held, stem, read)))).default_value(0)

        return tuple(
            (stem, name, description, held if isinstance(held, int) else icon(stem), number)
            for stem, name, description, held, number in preset.entries(
                sources,
                prefix=(
                    (
                        UNPICKED,
                        "None",
                        "Head stack as it stands, no preset written over it",
                        Icons.value(identity, Some("X")).default_value(NOTHING).map(lambda value: value(CLEAR)).default_value(0),
                        0,
                    ),
                ),
            )
        )

    def applied_look(self, identity: Identity, context: bpy.types.Context, key: str, strength: int, /) -> Outcome[bool]:
        """Applies a saved look and writes its scene selection inside the caller's undo boundary."""

        def applied(scene: bpy.types.Scene) -> Outcome[bool]:
            def selected(pick: StackLook, *, changed: bool) -> Outcome[bool]:
                with ExitStack() as scope:
                    scope.callback(self.picking_guard.reset, self.picking_guard.set(True))
                    return accumulated((written(pick, ("look",), key), written(pick, ("strength",), strength))).map(lambda fields: changed or any(field.is_some() for field in fields))

            desired = Ok(False) if key == UNPICKED else joined(lambda stack, preset: stack.looked(scene, preset, strength, context), self.bound(identity), self.preset.loaded(identity, key))
            return joined(lambda changed, pick: selected(pick, changed=changed), desired, self.looking.read(identity, scene))

        return rooted(bpy.types.Scene, context).bind(applied)

    @contextmanager
    def picking(self, identity: Identity) -> Generator[Changed]:
        """Holds the deferred preset write a pick or strength change queues."""

        def applied(scene: bpy.types.Scene, pick: StackLook, stacking: LayerStackService) -> Outcome[Option[str]]:
            return (
                Ok(NOTHING)
                if pick.look == UNPICKED
                else self.preset
                .loaded(identity, pick.look)
                .bind(lambda preset: stacking.looked(scene, preset, pick.strength, bpy.context))
                .map(lambda wrote: Some(f"Look {bpy.path.display_name(pick.look)}") if wrote else NOTHING)
            )

        def write(handle: Handle[bpy.types.Scene]) -> Outcome[Option[str]]:
            return handle.resolve().bind(lambda scene: joined(partial(applied, scene), self.looking.read(identity, scene), self.bound(identity)))

        with identity.scheduler.deferred(write) as deferred:
            yield lambda owner, _context: None if self.picking_guard.get() else id_data(bpy.types.Scene, owner).map(lambda scene: deferred(Handle.of(scene))).to_optional()

    # --- [MENUS]

    def menus(self, operators: Mapping[object, Command]) -> tuple[Menu, ...]:
        """Menus adding a layer source, appending an accepted effect, and stack commands beside layer rows."""
        effects = tuple((self.rows.phase(row).key, OperatorButton(target=Placement(operators[add_effect_to_layer], {"kind": row.kind}), keywords={"text": row.title})) for row in self.accepted)
        return (
            Menu(key=ADD_LAYER_KEY, description="Add layer source to stack", body=Dropdown(entries=tuple(OperatorButton(target=operators[body]) for body in LAYER_SOURCES))),
            Menu(key=ADD_EFFECT_KEY, title=Some("Add Effect"), description="Add effect to selected layer", body=Submenus(entries=effects, search=True)),
            Menu(key=SPECIALS_KEY, description="Stack and layer commands beside the layer rows", body=Dropdown(entries=tuple(OperatorButton(target=operators[body]) for body in STACK_COMMANDS))),
        )

    # --- [BINDING]

    def bound(self, identity: Identity) -> Outcome[LayerStackService]:
        """Binds the store of each layer's structure, layer rows, view attachments, and pass flags."""
        return combined(
            lambda layer_rows, view: LayerStackService(
                identity=identity,
                rows=self.rows,
                filtering=self.filtering,
                store=Stored.keyed(identity, OWNERSHIP.key, msgspec.msgpack.Decoder(GenericAlias(Mapping, (Key, GenericAlias(StoredLayer, (self.rows.form,)))))),
                layer_rows=layer_rows,
                view=view,
                flags=PassFlags.of(),
            ),
            self.layered.bound(identity),
            VIEW.bound(identity),
        )

    # --- [DOCUMENTS]

    def document(self, identity: Identity, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
        """Layered document of the scene's head stack at a saved frame, formed through the stack view, else the scene's."""
        return joined(
            lambda stacking, view, config: stack_documents.document(stacking, config, view.default_with(lambda: viewed(scene)), scene, frame, depth),
            self.bound(identity),
            self.view(identity, scene),
            processors.called(PyOpenColorIO.GetCurrentConfig, frame.path),
        )

    # --- [SECTIONS]

    def section(self, header: tuple[RowContent, ...] = ()) -> Section:
        """Returns the editor section under header rows, presets first."""
        return Section(key=OWNERSHIP.key, header=(Opens(target=PopupTarget(self.presets.key, PopupKind.PANEL), keywords={"text": ""}, icon=Some("PRESET")), *header), rows=(self,), opened=True)

    @cached_property
    def presets(self) -> Section:
        """Section of stack, layer, and effect preset listings, the popover the editor header opens."""
        return Section(
            key=f"{OWNERSHIP.key}_presets",
            description=f"Apply, add, or import {TITLE.lower()}, layer, and effect presets",
            rows=(Layout(builder=Some(lambda identity: self.presets_drawn(identity).map(lambda draw: (draw,))), prerequisites=(self,)),),
        )

    # --- [DRAWING]

    def presets_drawn(self, identity: Identity) -> Outcome[RowDraw]:
        """Returns the preset listing draws of each held stack, layer, or effect."""

        def listed(stacking: LayerStackService) -> Outcome[RowDraw]:
            listings = self.preset_listings(stacking)
            creating = self.operating[identity][new_stack]
            return accumulated(listing.drawn(identity) for listing in listings).map(lambda draws: partial(draw_presets, stacking, creating, tuple(zip(listings, draws))))

        return self.bound(identity).bind(listed)

    def drawn(self, identity: Identity) -> Outcome[RowDraw]:
        """Returns the draw of the layer list, then the selected layer's source, inputs, node editors, and effect panels."""
        return self.bound(identity).bind(
            lambda stacking: combined(
                partial(partial, self.editor_drawn, stacking),
                self.layer_list(stacking).drawn(identity),
                realized((Opens(target=PopupTarget(ADD_EFFECT_KEY, PopupKind.MENU), icon=Some("ADD")),), identity),
            )
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Stack refresh, operators, view attachment, layer rows, and frame size binding (layout runs during reconcile, never in draw callbacks)."""
        return self.refresh, self.operating, VIEW, self.layered, FrameSize.attachment

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns the extension's stack operators, menus, listings, preset popover, and deferred refresh handlers."""
        operators = self.operating[identity]

        def updated_scenes() -> Outcome[None]:
            self.refresh[identity]()
            return Ok(None)

        def rows(stacking: LayerStackService) -> Acquisitions:
            watched = ((bpy.types.RenderSettings, "film_transparent"), (bpy.types.ViewLayer, "name"), (bpy.types.ViewLayer, "use"), (bpy.types.Object, "lightgroup"), (bpy.types.World, "lightgroup"))
            handlers: tuple[Declaration, ...] = (
                UnitHandler(handlers=bpy.app.handlers.load_post, body=updated_scenes),
                *(Subscription(owner=owner, setting=prop, body=updated_scenes) for owner, prop in FRAMING.reads),
                *(Subscription(owner=owner, setting=owner.bl_rna.properties[name], body=updated_scenes) for owner, name in watched),
            )
            return (OWNERSHIP, *operators.values(), *self.menus(operators), *self.preset_listings(stacking), self.layer_list(stacking), Panel(section=self.presets, at=POPOVER), *handlers)

        return self.bound(identity).map(rows)

    # --- [LISTINGS]

    def preset_listings(self, stacking: LayerStackService) -> tuple[Listing[Valued[LayerStack]], Listing[Valued[StackLayer]], Listing[Valued[Entry]]]:
        """Stack, active layer, and last effect preset listings."""

        def applied(context: bpy.types.Context, value: Valued[LayerStack] | Valued[StackLayer] | Valued[Entry]) -> Outcome[Answer]:
            return stacking.applied(context, value).map(lambda wrote: Done() if wrote else Unchanged(reason="Stack matches preset"))

        def matched[T](read: Callable[[bpy.types.Context], Outcome[Valued[T]]], context: bpy.types.Context, values: tuple[Valued[T], ...]) -> Outcome[tuple[bool, ...]]:
            def equal(held: Valued[T], value: Valued[T]) -> bool:
                return held.structure == value.structure and value.rebased(held.prefix).map(lambda rebased_vals: rebased_vals == held.values).default_value(value=True)

            return read(context).map(lambda held: tuple(equal(held, value) for value in values))

        def valued_item[T](pick: Callable[[Selection], Outcome[tuple[T, Key]]], context: bpy.types.Context) -> Outcome[Valued[T]]:
            return stacking.selected(context).bind(
                lambda held: pick(held).bind(lambda found: captured(stacking.identity, held.entry, found[1]).map(lambda values: Valued(found[0], values=values, prefix=found[1])))
            )

        def last(held: Selection) -> Outcome[tuple[Entry, Key]]:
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

    # --- [EDITORS]

    def layer_list(self, stacking: LayerStackService) -> ItemList[bpy.types.PropertyGroup, LayerRow]:
        """Layer list top first with visibility, solo, and matte columns and edit side buttons."""

        def pressing(edit: Edit, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
            stacking.identity.telemetry.faulted(stacking.selected(context).bind(lambda held: self.draw_edit_button(layout, stacking.identity, edit, StackTarget(layer=held.active))))

        def spaced(layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
            layout.separator(type="SPACE")

        def toggles(layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
            layout.prop(holder, "visible", text="", icon="HIDE_OFF", toggle=1)
            layout.prop(holder, "solo", text="", icon="SOLO_ON", toggle=1)
            layout.prop(holder, "matte", text="", icon="MOD_MASK", toggle=1)

        return ItemList(
            key=f"{OWNERSHIP.key}_layers",
            collection=Member(
                root=bpy.types.NodeTree,
                path=(stacking.layer_rows.name, "layers"),
                reach=Some(lambda context: root_in(bpy.types.Scene, context).bind(lambda scene: stacking.head(scene).to_option()).map(lambda held: held[1])),
            ),
            active=Some(Member(root=bpy.types.Screen, path=(stacking.view.name, "active"), reach=Some(lambda context: option.of_optional(context.screen)))),
            cells=(toggles,),
            keywords={"sort_reverse": True},
            side=(
                Opens(target=PopupTarget(ADD_LAYER_KEY, PopupKind.MENU), keywords={"text": ""}, icon=Some("ADD")),
                partial(pressing, Edit.REMOVE),
                spaced,
                Opens(target=PopupTarget(SPECIALS_KEY, PopupKind.MENU), keywords={"text": ""}, icon=Some("DOWNARROW_HLT")),
                spaced,
                *(partial(pressing, edit) for edit in (Edit.DUPLICATE, Edit.UP, Edit.DOWN, Edit.RESET)),
            ),
            absent=(OperatorButton(target=self.operating[stacking.identity][new_stack]),),
            move=Some(stacking.moved),
        )

    def draw_edit_button(self, layout: bpy.types.UILayout, identity: Identity, edit: Edit, target: StackTarget) -> Outcome[None]:
        """Draws the icon button of one edit over a target."""
        return operator_button(layout, identity, Placement(self.operating[identity][edit_layer], {**msgspec.to_builtins(target), "action": edit.name}), {"text": "", "icon": edit.value})

    def editor_drawn(self, stacking: LayerStackService, listing: RowDraw, adding: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws the layer list top first, then the selected layer's source, inputs, node editors, and effect panels."""
        identity = stacking.identity
        operators = self.operating[identity]

        def edits_row(target_layout: bpy.types.UILayout, target: StackTarget) -> None:
            line = target_layout.row(align=True)
            seq.iter(identity.telemetry.faulted)(self.draw_edit_button(line, identity, edit, target) for edit in Edit)

        def mask(target_layout: bpy.types.UILayout, target: StackTarget) -> None:
            masking = operators[add_mask]
            identity.telemetry.faulted(operator_button(target_layout, identity, Placement(masking, msgspec.to_builtins(target)), {"text": masking.title, "icon": "MOD_MASK"}))

        def detail(held: Selection, layer: StackLayer) -> None:
            nodes, sockets, places = owned(held.tree, identity), input_sockets(InterfaceKeys.of(held.tree, identity)), layer.places

            def widgets(target_layout: bpy.types.UILayout, prefix: Key, inner: tuple[Key, ...]) -> None:
                def shown(key: Key) -> bool:
                    return key.startswith(f"{prefix}_") and not any(key.startswith(f"{nested}_") for nested in inner)

                node_editors(target_layout, (node for key, node in nodes.items() if shown(key)))
                seq.iter(identity.telemetry.faulted)(
                    interface_input(held.entry, socket.identifier).map(lambda owner: target_layout.prop(owner, "value"))
                    for key, socket in sockets.items()
                    if shown(key) and not socket.hide_in_modifier
                )

            def effected(call: tuple[StackTarget, Key, Entry]) -> None:
                at, place, entry = call
                header, body = layout.panel(f"{place}_{held.tree.session_uid}", default_closed=False)
                header.label(text=titled(type(entry.record)))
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
                    seq.iter(identity.telemetry.faulted)(
                        operator_button(outputs, identity, Placement(select, {"layer": at.layer, "output": output.name}), {"text": output.name, "translate": False})
                        for output in source.outputs
                        if output.enabled
                    )
                case None:
                    pass
            widgets(layout, layer.key, places)
            buttons = layout.row(align=True)
            mask(buttons, at)
            identity.telemetry.faulted(self.draw_edit_button(buttons, identity, Edit.RESET, at))
            seq.iter(partial(edits_row, layout))(msgspec.structs.replace(at, mask=index) for index in range(layer.blend.masks))
            seq.iter(effected)((msgspec.structs.replace(at, entry=index), place, entry) for index, (place, entry) in enumerate(zip(places, layer.effects)))

        listing(layout, holder, context)

        match stacking.selected(context):
            case Ok(Selection(layer=Ok(layer)) as held):
                detail(held, layer)
                adding(layout, holder, context)
            case _:
                pass


def draw_presets(stacking: LayerStackService, creating: Command, listings: tuple[tuple[Listed, RowDraw], ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws the preset listing of each held stack, layer, or effect, or New Stack when no stack exists."""
    stacking.identity.telemetry.faulted(
        rooted(bpy.types.Scene, context).bind(stacking.head).map(lambda _: None).or_else_with(lambda _: operator_button(layout, stacking.identity, Placement(creating), {"text": creating.title}))
    )
    seq.iter(lambda draw: draw(layout, holder, context))(draw for listing, draw in listings if listing.current(context).is_ok())


VIEW: Final = Attachment(key=f"{OWNERSHIP.key}_view", form=StackView, owner=bpy.types.Screen)

__all__ = ["LayerStackExtension"]
