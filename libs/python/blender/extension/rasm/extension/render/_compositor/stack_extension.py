"""Layer stack composition over the effects an extension offers: presets, the operator of every stack command, menus, the editor section with its layer list, the preset popover, the scene look pick tiling the presets, and the layered document of formed color and raw mask coverage with its export."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, nullcontext
from functools import cached_property, partial
from pathlib import Path
from types import GenericAlias, MappingProxyType
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block
from expression.extra.result import catch
import msgspec
import numpy as np
import numpy.typing as npt
import OpenImageIO
import PyOpenColorIO

from rasm.extension.commands.invocations import Open, Popup
from rasm.extension.commands.operators import Answer, BoundBody, Call, Command, Done, Empty, Invoke, Operator, Placement, PopupKind, PopupTarget, Unchanged
from rasm.extension.data._ids.store import Handle
from rasm.extension.data._lifecycle.identity import Identity, Key
from rasm.extension.data._lifecycle.registration import Acquisitions, Declaration, Handler, Resource, Subscription
from rasm.extension.data._lifecycle.reports import Refusal
from rasm.extension.data._rna.descriptors import Value
from rasm.extension.data._rna.paths import id_data, root_in, rooted, Struct
from rasm.extension.data._rna.properties import Callbacks, Changed, choices, EnumItem, IconedItem, rebound, titled
from rasm.extension.nodes._addressing import grouped_value, InterfaceKeys, owned
from rasm.extension.nodes._desired import item_key
from rasm.extension.render._color.spaces import viewed
from rasm.extension.render._compositor import stack_commands
from rasm.extension.render._compositor.editing import Arranger
from rasm.extension.render._compositor.editors import node_editors
from rasm.extension.render._compositor.effects import CompositorEffect, Entry
from rasm.extension.render._compositor.inputs import captured, entry_value, FRAMING, interface_input
from rasm.extension.render._compositor.layers import (
    Adjustment,
    COMPOSITE_PART,
    Copied,
    Edit,
    EffectAt,
    EffectMaskAt,
    EFFECTS,
    LayerAt,
    LayerEdit,
    LayerMaskAt,
    LayerRow,
    LayerRows,
    LayerStack,
    NodeKind,
    OutputChoice,
    OWNERSHIP,
    PassSourced,
    RecombinedSourced,
    stack_file,
    StackLayer,
    StackLook,
    StackTarget,
    StoredLayer,
    Switched,
    TermFiltering,
    TITLE,
    VIEW,
)
from rasm.extension.render._compositor.masks import MODE, OPACITY, photoshop
from rasm.extension.render._compositor.offered import Choice, OfferedEffects
from rasm.extension.render._compositor.recipes import Valued
from rasm.extension.render._compositor.stack_service import LayerStackService, nested_tree, Selection
from rasm.extension.render._outputs.exports import Layering
from rasm.extension.render._outputs.formats import extension
from rasm.extension.render._outputs.framing import FrameSize
from rasm.extension.render._view_layers.passes import PassFlags
from rasm.extension.settings._attachments import Attachment, Stored
from rasm.extension.settings._presets import Preset
from rasm.extension.ui._elements.menus import Dropdown, Menu, Submenus
from rasm.extension.ui._elements.panels import Panel, POPOVER
from rasm.extension.ui._layout.lists import ItemList
from rasm.extension.ui._layout.members import Member
from rasm.extension.ui._layout.rows import Layout, Opens, operator_button, OperatorButton, Property, realized, RowContent, RowDraw
from rasm.extension.ui._layout.sections import Section
from rasm.extension.ui._layout.templates import Gallery
from rasm.extension.ui._layout.values import Listing
from rasm.extension.ui._resources.icons import Icons
from rasm.extension.ui._resources.theme import CLEAR
from rasm.imaging import called, Coded, Depth, DisplayView, Document, DocumentLayers, Layer, LayerGroup, Multilayer, PixelLayer, unassociated
from rasm.records import accumulated, Fault, Outcome, paired, Reason, typed

# --- [TYPES] ----------------------------------------------------------------------------

type _Listed = Listing[Valued[LayerStack]] | Listing[Valued[StackLayer]] | Listing[Valued[Entry]]

# --- [CONSTANTS] ------------------------------------------------------------------------

_ADD_LAYER: Final[Key] = "add_layer"
_ADD_EFFECT: Final[Key] = "layer_effect_add"
_SPECIALS: Final[Key] = f"{OWNERSHIP.key}_specials"
_UNPICKED: Final = "NONE"
_MEDIA: Final = (*sorted(bpy.path.extensions_image), *sorted(bpy.path.extensions_movie))  # ty: ignore[missing-attribute]
_WATCHED: Final = tuple(
    (owner, owner.bl_rna.properties[name])
    for owner, name in ((bpy.types.RenderSettings, "film_transparent"), (bpy.types.ViewLayer, "name"), (bpy.types.ViewLayer, "use"), (bpy.types.Object, "lightgroup"), (bpy.types.World, "lightgroup"))
)
_STACK_COMMANDS: Final = (
    stack_commands.duplicate_stack,
    stack_commands.switch_stack,
    stack_commands.edit_nested_stack,
    stack_commands.copy_layer,
    stack_commands.copy_all_layers,
    stack_commands.clear_layers,
    stack_commands.remove_stack,
)
_LAYER_SOURCES: Final = (
    stack_commands.add_adjustment_layer,
    stack_commands.add_render_pass_layer,
    stack_commands.add_recombined_layer,
    stack_commands.add_node_layer,
    stack_commands.add_nested_stack,
    stack_commands.add_media,
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _presets_drawn(stacking: LayerStackService, creating: Command, listings: tuple[tuple[_Listed, RowDraw], ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws the preset listing of each held stack, layer, or effect, the New Stack button while no stack exists."""
    if rooted(bpy.types.Scene, context).bind(stacking.head).is_error():
        stacking.identity.reports.faulted(operator_button(layout, stacking.identity, Placement(creating), {"text": creating.title}))
    for listing, draw in listings:
        if listing.current(context).is_ok():
            draw(layout, holder, context)


def _layered(stacking: LayerStackService, config: PyOpenColorIO.Config, view: DisplayView, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
    """Layered document of formed color and raw mask coverage of the scene's head stack at a saved frame, formed through the view, nested stacks as groups.

    Returns:
        `Ok` of the document. `Error` of `absent` for a missing file, layer, or frame number, and `refused` for an unreadable number or opacity.
    """
    identity = stacking.identity
    number = (
        Block
        .of_seq(frame.parts.values())
        .try_head()
        .bind(lambda part: option.of_optional(try_downcast(str, part.getattribute("Frame", OpenImageIO.TypeString))))
        .to_result_with(partial(Fault.of, Reason.ABSENT, frame.path, member="Frame"))
        .bind(lambda text: catch(int, exception=ValueError)(text).map_error(partial(Fault.of, Refusal.REFUSED, frame.path)))
    )

    def read_tree(tree: bpy.types.NodeTree, record: LayerStack, at: int, valued: Callable[[Key], Outcome[Value]]) -> Outcome[tuple[DocumentLayers, npt.NDArray[np.float32]]]:
        shown = frozenset(layer.key for layer, _ in record.composited())
        nodes = owned(tree, identity)
        path = (
            Block
            .of_seq(nodes.values())
            .choose(lambda node: option.of_optional(try_downcast(bpy.types.CompositorNodeOutputFile, node)))
            .try_head()
            .bind(lambda node: option.of_optional(node.format).bind(extension).map(lambda suffix: Path(bpy.path.abspath(node.directory)) / f"{stack_file(tree.session_uid, Some(at))}{suffix}"))
            .to_result_with(partial(Fault.of, Reason.ABSENT, tree.nodes, member=bpy.types.CompositorNodeOutputFile))
        )

        def planes(file: Multilayer) -> Outcome[tuple[DocumentLayers, npt.NDArray[np.float32]]]:
            layers: dict[str, Layer] = {}
            for layer in file.layers:
                layers.setdefault(layer.name, layer)

            def raw(name: str) -> Outcome[npt.NDArray[np.float32]]:
                found = option.of_optional(layers.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member=name))
                return found.bind(lambda layer: file.plane(layer, layer.channels))

            def color(name: str) -> Outcome[tuple[npt.NDArray[Coded], npt.NDArray[Coded]]]:
                return raw(name).bind(lambda pixels: view.form(config, pixels)).map(unassociated).bind(lambda pixels: paired(depth.coded(pixels[..., :3]), depth.coded(pixels[..., 3])))

            def blend(layer: StackLayer) -> Outcome[tuple[object, float]]:
                read = partial(item_key, layer.key, StackLayer.blend)
                return paired(valued(read(MODE.key)), valued(read(OPACITY.key)).bind(partial(typed, float, layer.key)))

            def each(layer: StackLayer) -> Outcome[PixelLayer | LayerGroup]:
                visible = layer.key in shown
                if isinstance(layer.source, Adjustment):
                    return color(layer.composite_part).map(lambda codes: PixelLayer(name=layer.name, color=codes[0], alpha=codes[1], visible=visible))
                mask = raw(layer.mask_part).bind(lambda pixels: depth.coded(pixels[..., 0])).map(Some) if layer.blend.masks or layer.matte else Ok(NOTHING)
                nested = (
                    nested_tree(identity, tree, layer)
                    .filter(lambda _: layer.plain)
                    .map(
                        lambda inner: paired(stacking.read(inner), blend(layer)).bind(
                            lambda parts: read_tree(inner, parts[0], at, partial(grouped_value, identity, inner, nodes[layer.node])).map(
                                lambda held: LayerGroup(name=layer.name, layers=held[0], mode=photoshop(str(parts[1][0])), opacity=parts[1][1], visible=visible)
                            )
                        )
                    )
                )
                return nested.default_with(
                    lambda: paired(color(layer.key), mask, blend(layer)).map(
                        lambda parts: PixelLayer(name=layer.name, color=parts[0][0], alpha=parts[0][1], mask=parts[1], mode=photoshop(str(parts[2][0])), opacity=parts[2][1], visible=visible)
                    )
                )

            return paired(accumulated(each(layer) for layer in record.layers), raw(COMPOSITE_PART).bind(lambda pixels: view.form(config, pixels)).map(unassociated))

        return path.bind(Multilayer.read).bind(planes)

    def composed(entry: bpy.types.SceneCompositorEffect, tree: bpy.types.NodeTree, record: LayerStack, at: int) -> Outcome[Document]:
        density = scene.render.ppm_factor / scene.render.ppm_base
        space = view.colorspace(config).to_result_with(partial(Fault.of, Reason.ABSENT, config, member=f"{view.display}/{view.view}"))
        return paired(read_tree(tree, record, at, partial(entry_value, identity, entry)), space).bind(
            lambda parts: depth.coded(parts[0][1]).map(lambda composite: Document(layers=parts[0][0], composite=composite, colorspace=parts[1].getName(), density=density))
        )

    return stacking.head(scene).bind(lambda held: paired(stacking.read(held[1]), number).bind(lambda parts: composed(held[0], held[1], *parts)))


# --- [COMPOSITION] ----------------------------------------------------------------------


class LayerStackExtension(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Layer stacks over the effects an extension offers: layers take the effects ranked before `before`, every effect while unset, with stock looks, the term filter, the document view, and the preview icon of each look's tile.

    `tile` returns a stack preset's preview icon by its stem, the stock icon while it has none.
    """

    # --- [STATE]

    rows: OfferedEffects
    before: Option[CompositorEffect] = NOTHING
    looks: Mapping[str, Valued[LayerStack]] = MappingProxyType({})
    filtering: Option[TermFiltering] = NOTHING
    view: Callable[[Identity, bpy.types.Scene], Outcome[Option[DisplayView]]] = lambda _identity, _scene: Ok(NOTHING)
    tile: Option[Callable[[Identity, bpy.types.Scene, str, Valued[LayerStack]], Option[int]]] = NOTHING

    # --- [DECLARATIONS]

    def _preset[S: msgspec.Struct](self, key: Key, structure: type[S], stock: Mapping[str, Valued[S]] = MappingProxyType({})) -> Preset[Valued[S]]:
        """Presets of one generic structure over the offered records, with its input values."""
        return Preset(key=key, decoder=msgspec.json.Decoder(GenericAlias(Valued, (GenericAlias(structure, (self.rows.form,)),))), stock=stock)

    @cached_property
    def accepted(self) -> tuple[CompositorEffect, ...]:
        """Effects a layer accepts in rank order."""
        return tuple(row for row in self.rows.rows if self.before.map(lambda before: self.rows.rank(row) < self.rows.rank(before)).default_value(value=True))

    @cached_property
    def refresh(self) -> Resource[Callable[[], None]]:
        """Deferred refresh of every stack of an extension, the one queue layer row edits, scene changes, and file loads call."""
        return Resource[Callable[[], None]](made=lambda identity: identity.reports.deferred(lambda: self.bound(identity).bind(LayerStackService.refreshed)))

    @cached_property
    def operating(self) -> Resource[Mapping[object, Command]]:
        """Mapping[object, Command] of every stack command an extension registers, built once per extension, its stack pickers reading that extension's stacks and layer rows."""
        return Resource[Mapping[object, Command]](made=lambda identity: nullcontext(self.operators(identity)))

    @cached_property
    def layered(self) -> Attachment[LayerRows]:
        """Layer rows on the stack group owning each layer's name, flags, and order, a row edit queueing the stack refresh."""
        return Attachment(key=f"{OWNERSHIP.key}_layers", form=LayerRows, owner=bpy.types.NodeTree, changed=Some(lambda identity: nullcontext(lambda _owner, _context: self.refresh[identity]())))

    @cached_property
    def preset(self) -> Preset[Valued[LayerStack]]:
        """Stack presets with their input values over the stock looks."""
        return self._preset(OWNERSHIP.key, LayerStack, self.looks)

    @cached_property
    def layer_preset(self) -> Preset[Valued[StackLayer]]:
        """Presets of one layer with its input values."""
        return self._preset(f"{OWNERSHIP.key}_layer", StackLayer)

    @cached_property
    def entry_preset(self) -> Preset[Valued[Entry]]:
        """Presets of one effect with its blend and input values."""
        return self._preset(f"{OWNERSHIP.key}_entry", Entry)

    @cached_property
    def layering(self) -> Layering:
        """Layered document export of the head stack at a saved frame."""
        return Layering(key=OWNERSHIP.key, document=self.document)

    # --- [LOOKS]

    @cached_property
    def looking(self) -> Attachment[StackLook]:
        """Scene pick of a stack preset and its strength, its items the presets under their tiles, a pick or strength change writing the preset over the head stack."""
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
        """Item rows of the unpicked state under the clear icon at the value an unset pick holds, then the stack presets, each under its tile's preview icon."""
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
                        _UNPICKED,
                        "None",
                        "Head stack as it stands, no preset written over it",
                        Icons.value(identity, Some("X")).default_value(NOTHING).map(lambda value: value(_UNPICKED, CLEAR)).default_value(0),
                        0,
                    ),
                ),
            )
        )

    @contextmanager
    def picking(self, identity: Identity) -> Generator[Changed]:
        """Holds the deferred preset write a pick or strength change queues."""

        def applied(scene: bpy.types.Scene, pick: StackLook, stacking: LayerStackService) -> Outcome[Option[str]]:
            return (
                Ok(NOTHING)
                if pick.look == _UNPICKED
                else self.preset
                .loaded(identity, pick.look)
                .bind(lambda preset: stacking.looked(scene, preset, pick.strength, bpy.context))
                .map(lambda wrote: Some(f"Look {bpy.path.display_name(pick.look)}") if wrote else NOTHING)
            )

        def write(handle: Handle[bpy.types.Scene]) -> Outcome[Option[str]]:
            return handle.resolve().bind(lambda scene: paired(self.looking.read(identity, scene), self.bound(identity)).bind(lambda parts: applied(scene, *parts)))

        with identity.reports.deferred(write) as deferred:
            yield lambda owner, _context: id_data(bpy.types.Scene, owner).map(lambda scene: deferred(Handle.of(scene))).to_optional()

    # --- [COMMANDS]

    def command[T: bpy.types.PropertyGroup](self, body: Callable[[LayerStackService, Call[T]], Outcome[Answer]], form: type[T], invoke: Option[Invoke[T]] = NOTHING) -> tuple[object, Command]:
        """Returns a stack command body with the operator running it over the calling extension's stacking, keyed and described by the body."""
        return body, Operator[T](form=form, run=BoundBody(self.bound, body), invoke=invoke)

    def operators(self, identity: Identity) -> Mapping[object, Command]:
        """Builds the operator of every stack command once for an extension, its stack pickers listing the extension's stacks and the chosen stack's layer rows, its effect choice the accepted effects."""

        def stacks(_owner: Struct, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
            return choices((tree.name, tree.name, "") for tree, _ in OWNERSHIP.held(identity))

        def layers(owner: Copied, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
            return choices(
                (row.key, row.name, "")
                for attached in self.layered.bound(identity).to_option().to_list()
                for tree, _ in OWNERSHIP.held(identity)
                if tree.name == owner.stack
                for row in attached.struct(tree).layers
            )

        switched, copied = rebound(Switched, stack=Callbacks(items=stacks)), rebound(Copied, stack=Callbacks(items=stacks), layer=Callbacks[Copied](items=layers))
        chosen = rebound(Choice, kind=Callbacks(items=choices((row.kind, row.title, row.description) for row in self.accepted)))
        return MappingProxyType(
            dict((
                self.command(stack_commands.new_stack, Empty),
                self.command(stack_commands.duplicate_stack, Empty),
                self.command(stack_commands.switch_stack, switched, Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup)))),
                self.command(stack_commands.edit_nested_stack, Empty),
                self.command(stack_commands.copy_layer, copied, Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog)))),
                self.command(stack_commands.copy_all_layers, switched, Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup)))),
                self.command(stack_commands.clear_layers, Empty),
                self.command(stack_commands.remove_stack, Empty),
                self.command(stack_commands.add_adjustment_layer, Empty),
                self.command(stack_commands.add_render_pass_layer, PassSourced, Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog)))),
                self.command(stack_commands.add_recombined_layer, RecombinedSourced, Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog)))),
                self.command(stack_commands.add_node_layer, NodeKind, Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup)))),
                self.command(stack_commands.add_nested_stack, switched, Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup)))),
                self.command(stack_commands.add_media, Empty, Some(Open[Empty](extensions=lambda _: _MEDIA))),
                self.command(stack_commands.select_output, OutputChoice),
                self.command(stack_commands.add_mask, LayerEdit),
                self.command(stack_commands.edit_layer, LayerEdit),
                self.command(stack_commands.add_effect_to_layer, chosen),
            ))
        )

    # --- [MENUS]

    def menus(self, operators: Mapping[object, Command]) -> tuple[Menu, ...]:
        """Menus adding a layer of each source, appending an accepted effect, one submenu per phase where accepted effects span more than one, and the stack commands beside the layer rows."""
        effects = tuple(
            (self.rows.phase(row).key, OperatorButton(target=Placement(operators[stack_commands.add_effect_to_layer], {"kind": row.kind}), keywords={"text": row.title})) for row in self.accepted
        )
        return (
            Menu(key=_ADD_LAYER, description="Add layer source to stack", body=Dropdown(entries=tuple(OperatorButton(target=operators[body]) for body in _LAYER_SOURCES))),
            Menu(key=_ADD_EFFECT, title=Some("Add Effect"), description="Add effect to selected layer", body=Submenus(entries=effects)),
            Menu(key=_SPECIALS, description="Stack and layer commands beside the layer rows", body=Dropdown(entries=tuple(OperatorButton(target=operators[body]) for body in _STACK_COMMANDS))),
        )

    # --- [BINDING]

    def bound(self, identity: Identity) -> Outcome[LayerStackService]:
        """Binds the store of each layer's structure, the layer rows and view attachments, and pass flags of an extension."""
        return paired(self.layered.bound(identity), VIEW.bound(identity)).map(
            lambda parts: LayerStackService(
                identity=identity,
                rows=self.rows,
                filtering=self.filtering,
                store=Stored.keyed(identity, OWNERSHIP.key, msgspec.msgpack.Decoder(GenericAlias(dict, (Key, GenericAlias(StoredLayer, (self.rows.form,)))))),
                layer_rows=parts[0],
                view=parts[1],
                flags=PassFlags.of(),
            )
        )

    # --- [DOCUMENTS]

    def document(self, identity: Identity, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
        """Layered document of the scene's head stack at a saved frame, formed through the stack view, else the scene's."""
        return paired(self.bound(identity), self.view(identity, scene), called(PyOpenColorIO.GetCurrentConfig, frame.path)).bind(
            lambda parts: _layered(parts[0], parts[2], parts[1].default_with(lambda: viewed(scene)), scene, frame, depth)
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
        """Returns the preset listing draws of each held stack, layer, or effect, the New Stack button while no stack exists."""

        def listed(stacking: LayerStackService) -> Outcome[RowDraw]:
            listings = self._preset_listings(stacking)
            creating = self.operating[identity][stack_commands.new_stack]
            return accumulated(listing.drawn(identity) for listing in listings).map(lambda draws: partial(_presets_drawn, stacking, creating, tuple(zip(listings, draws))))

        return self.bound(identity).bind(listed)

    def drawn(self, identity: Identity) -> Outcome[RowDraw]:
        """Returns the draw of the layer list, then the selected layer's source, inputs, and node editors, and one panel per layer effect."""
        return self.bound(identity).bind(
            lambda stacking: paired(self._layer_list(stacking).drawn(identity), realized((Opens(target=PopupTarget(_ADD_EFFECT, PopupKind.MENU), icon=Some("ADD")),), identity)).map(
                lambda parts: partial(self._editor_drawn, stacking, *parts)
            )
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Stack refresh and operators, view attachment, layer rows with the frame size binding stacks read, and the arranger placing owned stack nodes."""
        return self.refresh, self.operating, VIEW, self.layered, FrameSize.attachment, Arranger()

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns the extension's stack operators and menus over them, listings, the preset popover the section header opens, and the handlers and subscriptions queueing the stack refresh."""
        operators = self.operating[identity]

        def updated_scenes() -> Outcome[None]:
            self.refresh[identity]()
            return Ok(None)

        def rows(stacking: LayerStackService) -> Acquisitions:
            handlers: tuple[Declaration, ...] = (
                Handler(handlers=bpy.app.handlers.load_post, body=updated_scenes),
                *(Subscription(owner=owner, setting=prop, body=updated_scenes) for owner, prop in (*FRAMING.reads, *_WATCHED)),
            )
            return (OWNERSHIP, *operators.values(), *self.menus(operators), *self._preset_listings(stacking), self._layer_list(stacking), Panel(section=self.presets, at=POPOVER), *handlers)

        return self.bound(identity).map(rows)

    # --- [LISTINGS]

    def _preset_listings(self, stacking: LayerStackService) -> tuple[Listing[Valued[LayerStack]], Listing[Valued[StackLayer]], Listing[Valued[Entry]]]:
        """Stack, active layer, and last effect preset listings, each preset holding the input values at its item keys."""

        def applied(context: bpy.types.Context, value: Valued[LayerStack] | Valued[StackLayer] | Valued[Entry]) -> Outcome[Answer]:
            return stacking.applied(context, value).map(lambda wrote: Done() if wrote else Unchanged(reason="Stack matches preset"))

        def matched[T](read: Callable[[bpy.types.Context], Outcome[Valued[T]]], context: bpy.types.Context, values: tuple[Valued[T], ...]) -> Outcome[tuple[bool, ...]]:
            def equal(held: Valued[T], value: Valued[T]) -> bool:
                return held.structure == value.structure and value.rebased(held.prefix).map(lambda values: values == held.values).default_value(value=True)

            return read(context).map(lambda held: tuple(equal(held, value) for value in values))

        def valued[T](pick: Callable[[Selection], Outcome[tuple[T, Key]]], context: bpy.types.Context) -> Outcome[Valued[T]]:
            return stacking.selected(context).bind(
                lambda held: pick(held).bind(lambda found: captured(stacking.identity, held.entry, found[1]).map(lambda values: Valued(structure=found[0], values=values, prefix=found[1])))
            )

        def last(held: Selection) -> Outcome[tuple[Entry, Key]]:
            return held.layer.bind(
                lambda found: Block.of_seq(tuple(zip(found.effects, found.places))[-1:]).try_head().to_result_with(partial(Fault.of, Reason.ABSENT, found.name, member=item_key(EFFECTS)))
            )

        stack = partial(valued, lambda held: Ok((held.record, "")))
        layer = partial(valued, lambda held: held.layer.map(lambda found: (found, found.key)))
        effect = partial(valued, last)
        return (
            Listing(preset=self.preset, current=stack, matches=partial(matched, stack), applied=applied),
            Listing(preset=self.layer_preset, current=layer, matches=partial(matched, layer), applied=applied),
            Listing(preset=self.entry_preset, current=effect, matches=partial(matched, effect), applied=applied),
        )

    # --- [EDITORS]

    def _layer_list(self, stacking: LayerStackService) -> ItemList[bpy.types.PropertyGroup, LayerRow]:
        """Layer list top first with visibility, solo, and matte columns and edit side buttons, dragged to reorder."""

        def pressing(edit: Edit, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
            stacking.identity.reports.faulted(stacking.selected(context).bind(lambda held: self._edited(layout, stacking.identity, edit, LayerAt(layer=held.active))))

        def spaced(layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
            layout.separator(type="SPACE")

        return ItemList(
            key=f"{OWNERSHIP.key}_layers",
            collection=Member(
                root=bpy.types.NodeTree,
                path=(stacking.layer_rows.name, "layers"),
                reach=Some(lambda context: root_in(bpy.types.Scene, context).bind(lambda scene: stacking.head(scene).to_option()).map(lambda held: held[1])),
            ),
            active=Some(Member(root=bpy.types.Screen, path=(stacking.view.name, "active"), reach=Some(lambda context: option.of_optional(context.screen)))),
            cells=tuple(Property(target=Member(root=LayerRow, path=(member,)), keywords={"text": ""}) for member in ("visible", "solo", "matte")),
            enabled=Some(lambda context, _ui, row: stacking.selected(context).map(lambda found: any(shown.key == row.key for shown, _ in found.record.composited()))),
            keywords={"sort_reverse": True},
            side=(
                Opens(target=PopupTarget(_ADD_LAYER, PopupKind.MENU), keywords={"text": ""}, icon=Some("ADD")),
                partial(pressing, Edit.REMOVE),
                spaced,
                Opens(target=PopupTarget(_SPECIALS, PopupKind.MENU), keywords={"text": ""}, icon=Some("DOWNARROW_HLT")),
                spaced,
                *(partial(pressing, edit) for edit in (Edit.DUPLICATE, Edit.UP, Edit.DOWN, Edit.RESET)),
            ),
            absent=(OperatorButton(target=self.operating[stacking.identity][stack_commands.new_stack]),),
            move=Some(stacking.moved),
        )

    def _edited(self, layout: bpy.types.UILayout, identity: Identity, edit: Edit, target: StackTarget) -> Outcome[None]:
        """Draws the icon button of one edit over a target."""
        return operator_button(layout, identity, Placement(self.operating[identity][stack_commands.edit_layer], {**msgspec.to_builtins(target), "action": edit.name}), {"text": "", "icon": edit.value})

    def _editor_drawn(self, stacking: LayerStackService, listing: RowDraw, adding: RowDraw, layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws the layer list top first, then the selected layer's source, inputs, and node editors, and one panel per layer effect."""
        identity = stacking.identity
        operators = self.operating[identity]

        def edits_row(layout: bpy.types.UILayout, target: StackTarget) -> None:
            line = layout.row(align=True)
            for edit in Edit:
                identity.reports.faulted(self._edited(line, identity, edit, target))

        def mask(layout: bpy.types.UILayout, target: LayerAt | EffectAt) -> None:
            masking = operators[stack_commands.add_mask]
            identity.reports.faulted(operator_button(layout, identity, Placement(masking, msgspec.to_builtins(target)), {"text": masking.title, "icon": "MOD_MASK"}))

        def detail(held: Selection, layer: StackLayer) -> None:
            nodes, sockets, places = owned(held.tree, identity), InterfaceKeys.of(held.tree, identity).sockets, layer.places

            def widgets(layout: bpy.types.UILayout, prefix: Key, inner: tuple[Key, ...]) -> None:
                keys = frozenset(key for key in (*nodes, *sockets) if key.startswith(f"{prefix}_") and not any(key.startswith(f"{nested}_") for nested in inner))
                node_editors(layout, (node for key, node in nodes.items() if key in keys))
                for identifier in (identifier for key, identifier in sockets.items() if key in keys):
                    identity.reports.faulted(interface_input(held.entry, identifier).map(lambda owner: layout.prop(owner, "value")))

            def effected(layout: bpy.types.UILayout, at: EffectAt, place: Key, entry: Entry) -> None:
                header, body = layout.panel(f"{place}_{held.tree.session_uid}", default_closed=False)
                header.label(text=titled(type(entry.record)))
                edits_row(header, at)
                for inner in option.of_optional(body).to_list():
                    widgets(inner, place, ())
                    mask(inner, at)
                    for index in range(entry.blend.masks):
                        edits_row(inner, EffectMaskAt(layer=at.layer, entry=at.entry, mask=index))

            at = LayerAt(layer=held.active)
            for source in option.of_optional(nodes.get(layer.node)).to_list():
                source.draw_buttons_ext(context, layout)
                layout.template_node_inputs(source)
                outputs = layout.row(align=True)
                for output in (output for output in source.outputs if output.enabled):
                    identity.reports.faulted(
                        operator_button(outputs, identity, Placement(operators[stack_commands.select_output], {"layer": at.layer, "output": output.name}), {"text": output.name, "translate": False})
                    )
            widgets(layout, layer.key, places)
            buttons = layout.row(align=True)
            mask(buttons, at)
            identity.reports.faulted(self._edited(buttons, identity, Edit.RESET, at))
            for index in range(layer.blend.masks):
                edits_row(layout, LayerMaskAt(layer=at.layer, mask=index))
            for index, (place, entry) in enumerate(zip(places, layer.effects)):
                effected(layout, EffectAt(layer=at.layer, entry=index), place, entry)

        listing(layout, holder, context)
        for held in stacking.selected(context).to_option().to_list():
            for layer in held.layer.to_option().to_list():
                detail(held, layer)
                adding(layout, holder, context)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LayerStackExtension"]
