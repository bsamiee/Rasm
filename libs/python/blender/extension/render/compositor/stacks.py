"""Compositor layer stacks: PEP 695 layer/stack/preset algebra, zero-scratch source output inspection, stack reconciliation and multilayer document export, stack commands, and the layer stack editor extension."""

from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from contextvars import ContextVar
from enum import Enum
from functools import cached_property, partial, reduce
import itertools
from pathlib import Path
from types import GenericAlias, MappingProxyType, MemberDescriptorType
from typing import Annotated, Final, final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.color import processors
from rasm.imaging.color.processors import called as ocio_called
from rasm.imaging.color.processors import DisplayView
from rasm.imaging.files.buffers import Coded, Depth, unassociated
from rasm.imaging.files.documents import Document, DocumentLayers, LayerGroup, PixelLayer
from rasm.imaging.files.multilayer import Multilayer
from rasm.imaging.geometry.frames import Raster
from rasm.records import accumulated, amended, Case, combined, Fault, focused, joined, Lens, Outcome, paired, Reason, typed
from rasm.rendering.outputs import Output

from ...commands.invocations import Open, Popup
from ...commands.operators import Answer, BoundBody, Call, called, Command, Done, Empty, Invoke, Operator, Placement, PopupKind, PopupTarget, Unchanged
from ...data.ids.ids import Handle, IdName
from ...data.ids.images import loaded, Tag
from ...data.ids.ownership import Mark, Ownership, released, retained, Saved, tracked
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource, Subscription, UnitHandler
from ...data.rna.descriptors import converted_value, Value, written
from ...data.rna.paths import id_data, RnaPath, root_in, rooted, Struct, struct_at, subclass
from ...data.rna.properties import Callbacks, case_choices, Changed, choices, enum_choices, EnumItem, IconedItem, rebound, titled
from ...data.rna.snapshots import assigned, Snapshot
from ...errors import HostReason
from ...nodes.expressions import built as built_group
from ...nodes.expressions import lowered
from ...nodes.expressions import placed as placed_group
from ...nodes.graph import Expr, FrameNode, group_input, INPUTS, math, Members, switched
from ...nodes.interface import DATA_TYPES, grouped_value, Interface, InterfaceKeys, InterfacePanel, item_key, new_group, ordered_items, owned, Socket
from ...nodes.reconcile import arrange_tree, created, group_set, NodeGroup, reconciled
from ...settings.attachments import Attached, Attachment, Stored
from ...settings.presets import Preset
from ...ui.elements.menus import Dropdown, Menu, Submenus
from ...ui.elements.panels import Panel, POPOVER
from ...ui.layout.lists import ItemList
from ...ui.layout.members import Member
from ...ui.layout.rows import Layout, Opens, operator_button, OperatorButton, Property, realized, RowContent, RowDraw
from ...ui.layout.sections import Section
from ...ui.layout.templates import Gallery
from ...ui.layout.values import Listing
from ...ui.resources.icons import Icons
from ...ui.resources.theme import CLEAR
from .._compositor.recombination import LightGroups, Recombination, Recombined, TermFilter
from .._outputs.exports import Layering
from .._outputs.formats import extension, FileItem, FileItems, OutputFormat
from .._outputs.framing import FrameSize
from .._outputs.paths import Pathed
from .._view_layers.passes import PassFlags, PassRequest, required, used
from .._view_layers.sources import lobe_group
from ..color.spaces import viewed
from .catalog import Choice, OfferedEffects
from .color_ops import COLOR_INPUT, COLOR_RESULT, with_alpha
from .effects import (
    added_entry,
    CameraFrame,
    captured,
    CompositorEffect,
    CompositorRecord,
    defaulted,
    entered,
    Entry,
    entry_value,
    FRAME,
    FRAME_ASPECT,
    FRAME_SCALE,
    FRAMING,
    interface_input,
    Mix,
    Pinned,
    Prepared,
    rebased,
    relocated,
    restored,
    snapshot,
    StackEnd,
    Stage,
    Toward,
    valued,
)
from .geometry import Blend, FrameSpace, KEY, luminance_group, mask_coverage, matte, mixed_back, MODE, OPACITY, photoshop, relayed, TRACK_MATTE
from .recipes import Valued
from .workspace import node_editors

# --- [TYPES] ----------------------------------------------------------------------------

type Source = Adjustment | RenderPass | NodeSource | Recombined
type StackTarget = LayerAt | EffectAt | LayerMaskAt | EffectMaskAt
type Order = tuple[Option[int], ...]
type LayerRowCollection = bpy.types.bpy_prop_collection_idprop[LayerRow]
type Listed = Listing[Valued[LayerStack]] | Listing[Valued[StackLayer]] | Listing[Valued[Entry]]
type StageTarget = tuple[
    tuple[bpy.types.CompositorNodeGroup, ...], CompositorEffect, Entry, Callable[[Stage], Outcome[Option[Prepared]]], Mapping[tuple[bpy.types.CompositorNodeGroup, ...], tuple[Key, ...]]
]


class Edit(Enum):
    """Edits of layers, effects, and masks, each valued by its button icon."""

    REMOVE = "REMOVE"
    DUPLICATE = "DUPLICATE"
    UP = "TRIA_UP"
    DOWN = "TRIA_DOWN"
    RESET = "LOOP_BACK"

    def reordered(self, index: int, count: int, *, drawn_reversed: bool = False) -> Order:
        """Returns the prior position each position holds after the edit of `index`, `Nothing` where a reset item takes its defaults."""
        match self:
            case Edit.REMOVE:
                return tuple(Some(position) for position in range(count) if position != index)
            case Edit.DUPLICATE:
                return tuple(Some(position) for position in (*range(index + 1), index, *range(index + 1, count)))
            case Edit.RESET:
                return tuple(NOTHING if position == index else Some(position) for position in range(count))
            case Edit.UP | Edit.DOWN:
                step = Toward.UP if self is Edit.UP else Toward.DOWN
                other = count - 1 - step.stepped(count - 1 - index, count) if drawn_reversed else step.stepped(index, count)
                return tuple(Some(other if position == index else index if position == other else position) for position in range(count))


# --- [CONSTANTS] ------------------------------------------------------------------------

AFFINE: Final = Interface(
    inputs=(
        Socket(key="position", kind=bpy.types.NodeSocketVector2D, description="Offset in frame fractions", default_value=(0.0, 0.0)),
        Socket(key="rotation", kind=bpy.types.NodeSocketFloatAngle, description="Turn about pivot"),
        Socket(key="scale", kind=bpy.types.NodeSocketVector2D, description="Signed factor per frame axis", default_value=(1.0, 1.0)),
        Socket(key="skew", kind=bpy.types.NodeSocketVector2D, description="Horizontal and vertical shear angles", default_value=(0.0, 0.0)),
        Socket(key="pivot", kind=bpy.types.NodeSocketVector2D, description="Fixed point of scale, shear, and rotation", default_value=(0.5, 0.5)),
    )
)
IMAGE_OUTPUT: Final = "Image"
COMPOSITE_PART: Final = "Composite"
OWNERSHIP: Final = Ownership(kind=bpy.types.CompositorNodeTree, key="layer_stack", saved=Saved.ALWAYS, single=False)
TITLE: Final = bpy.path.display_name(OWNERSHIP.key)
PINNED: Final = Pinned(ownership=OWNERSHIP, edge=StackEnd.HEAD)
AFFINE_KEY: Final[Key] = "affine"
FRAME_KEYS: Final = frozenset(socket.key for socket in FRAME)
ADD_LAYER_KEY: Final[Key] = "add_layer"
ADD_EFFECT_KEY: Final[Key] = "layer_effect_add"
SPECIALS_KEY: Final[Key] = f"{OWNERSHIP.key}_specials"
UNPICKED: Final = "NONE"
MEDIA_EXTENSIONS: Final[tuple[str, ...]] = (*sorted(bpy.path.__dict__.get("extensions_image", ())), *sorted(bpy.path.__dict__.get("extensions_movie", ())))
WATCHED_PROPS: Final = tuple(
    (owner, owner.bl_rna.properties[name])
    for owner, name in ((bpy.types.RenderSettings, "film_transparent"), (bpy.types.ViewLayer, "name"), (bpy.types.ViewLayer, "use"), (bpy.types.Object, "lightgroup"), (bpy.types.World, "lightgroup"))
)
EEVEE_PASS_NAMES: Final[Mapping[str, str]] = MappingProxyType({
    "use_pass_diffuse_direct": "Diffuse Direct",
    "use_pass_glossy_direct": "Glossy Direct",
    "use_pass_transmission_direct": "Transmission Direct",
    "use_pass_volume_direct": "Volume Direct",
    "use_pass_transparent": "Transparent",
})
WORKBENCH_PASS_FLAGS: Final = frozenset({"use_pass_combined", "use_pass_z", "use_pass_grease_pencil"})
EEVEE_EXCLUDED_FLAGS: Final = frozenset({
    "use_pass_uv",
    "use_pass_object_index",
    "use_pass_material_index",
    "use_pass_diffuse_indirect",
    "use_pass_glossy_indirect",
    "use_pass_transmission_indirect",
    "use_pass_subsurface_direct",
    "use_pass_subsurface_indirect",
    "use_pass_subsurface_color",
    "use_pass_bloom",
})
CYCLES_EXCLUDED_FLAGS: Final = frozenset({"use_pass_shadow"})
CORE_PASS_NAMES: Final[Mapping[str, tuple[str, ...]]] = MappingProxyType({
    "use_pass_combined": ("Image", "Alpha"),
    "use_pass_z": ("Depth",),
    "use_pass_emit": ("Emission",),
    "use_pass_cryptomatte_accurate": (),
})
CRYPTO_PREFIXES: Final[Mapping[str, str]] = MappingProxyType({
    "use_pass_cryptomatte_object": "CryptoObject",
    "use_pass_cryptomatte_material": "CryptoMaterial",
    "use_pass_cryptomatte_asset": "CryptoAsset",
})

# --- [CHOICES] --------------------------------------------------------------------------


def view_layer_items(_owner: Struct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """Used view layer items of the context scene."""
    return choices((layer.name, layer.name, "") for scene in option.of_optional(context).bind(lambda held: option.of_optional(held.scene)).to_list() for layer in used(scene))


# --- [MODELS] ---------------------------------------------------------------------------


class Adjustment(Case, frozen=True):
    """Composite beneath through layer effects."""


class RenderPass(Case, frozen=True, kw_only=True):
    """One output of a scene view layer."""

    layer: str
    output: str = IMAGE_OUTPUT


class NodeSource(Case, frozen=True, kw_only=True):
    """Owned compositor source node with editable settings."""

    node: str
    output: str


class LayerAt(Case, frozen=True, kw_only=True):
    """Edit of one layer."""

    layer: int


class EffectAt(Case, frozen=True, kw_only=True):
    """Edit of one effect within a layer."""

    layer: int
    entry: int


class LayerMaskAt(Case, frozen=True, kw_only=True):
    """Edit of one layer mask."""

    layer: int
    mask: int


class EffectMaskAt(Case, frozen=True, kw_only=True):
    """Edit of one effect's blend mask."""

    layer: int
    entry: int
    mask: int


@final
class StackLayer[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Source through compositor effects and placement, blended over the layers beneath, its values held by the stack group's inputs."""

    key: str
    name: str
    source: Source
    effects: Final[tuple[Entry[R], ...]] = ()
    blend: Blend = Blend()
    matte: bool = False
    visible: bool = True
    solo: bool = False

    @property
    def node(self) -> Key:
        """Key of the layer's owned source node."""
        return item_key(self.key, StackLayer.source)

    @property
    def places(self) -> tuple[Key, ...]:
        """Item key prefix of each effect's inputs in order, effects counted from one."""
        return tuple(item_key(self.key, EFFECTS, index) for index in range(1, len(self.effects) + 1))

    @property
    def mask_part(self) -> str:
        """Multilayer frame part holding the layer's mask coverage."""
        return f"{self.key} Mask"

    @property
    def composite_part(self) -> str:
        """Multilayer frame part holding the composite through the layer."""
        return f"{self.key} {COMPOSITE_PART}"

    @property
    def plain(self) -> bool:
        """Whether the layer composites its source unmasked, unmatted, and through no effect."""
        return not self.blend.masks and not self.matte and not self.effects


@final
class LayerStack[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Layers ordered bottom first over a transparent frame, the list drawing them top first."""

    layers: Final[tuple[StackLayer[R], ...]] = ()

    def composited(self) -> tuple[tuple[StackLayer[R], Option[StackLayer[R]]], ...]:
        """Selects visible layers under solo, leaving out layers used as mattes by participating layers."""
        soloed = any(layer.solo for layer in self.layers)
        beneath: tuple[Option[StackLayer[R]], ...] = (NOTHING, *map(Some, self.layers))
        shown = tuple(layer.visible and (layer.solo or not soloed) for layer in self.layers)
        consumed = (*(visible and layer.matte for layer, visible in zip(self.layers[1:], shown[1:])), False)
        return tuple((layer, below) for layer, below, visible, is_matte in zip(self.layers, beneath, shown, consumed) if visible and not is_matte)

    def fresh(self) -> Iterator[Key]:
        """Layer keys the stack holds no layer under, in order."""
        taken = frozenset(layer.key for layer in self.layers)
        return (key for index in itertools.count(1) for key in (f"layer_{index}",) if key not in taken)

    def layer(self, index: int) -> Outcome[StackLayer[R]]:
        """Returns the layer at a bottom-first index, absent past the stack."""
        return option.of_optional(self.layers[index] if 0 <= index < len(self.layers) else None).to_result_with(partial(Fault.of, Reason.ABSENT, type(self), member=index))

    def edited(self, edit: Edit, target: StackTarget, seeded: Callable[[CompositorRecord], Outcome[CompositorRecord]]) -> Outcome[tuple["LayerStack", int, Order]]:
        """Applies an edit to a target's item, answering the edited stack, active layer index, and prior value order."""
        absent = partial(Fault.of, Reason.ABSENT, type(self), member=target)
        match target:
            case LayerMaskAt(layer=layer, mask=index) | EffectMaskAt(layer=layer, mask=index):
                return (
                    self
                    .blended(target)
                    .filter(lambda blend: 0 <= index < blend.masks)
                    .to_result_with(absent)
                    .bind(lambda blend: self.masked(target, {Edit.REMOVE: -1, Edit.DUPLICATE: 1}.get(edit, 0)).map(lambda stack: (stack, layer, edit.reordered(index, blend.masks))))
                )
            case LayerAt(layer=index):
                lens: Lens = (LAYERS,)
            case EffectAt(layer=layer, entry=index):
                lens = (LAYERS, layer, EFFECTS)

        def fresh(item: object) -> Outcome[object]:
            match item:
                case StackLayer():
                    return Ok(msgspec.structs.replace(item, blend=Blend(), matte=False))
                case Entry(record=record):
                    return seeded(record).map(lambda value: Entry(record=value))
                case _:
                    return Ok(item)

        def applied_edit(items: tuple[object, ...]) -> Outcome[tuple[LayerStack, int, Order]]:
            order = edit.reordered(index, len(items), drawn_reversed=isinstance(target, LayerAt))
            kept = accumulated(prior.map(lambda at: Ok(items[at])).default_with(lambda: fresh(items[index])) for prior in order)
            moved = max((position for position, prior in enumerate(order) if prior == Some(index)), default=index if edit is Edit.RESET else max(index - 1, 0))
            active = moved if isinstance(target, LayerAt) else target.layer
            return kept.bind(lambda changed: amended(tuple, self, lens, lambda _: changed).to_result_with(absent).map(lambda stack: (stack, active, order)))

        found = focused(tuple, self, lens).filter(lambda items: 0 <= index < len(items))
        return found.to_result_with(absent).bind(applied_edit)

    def blended(self, target: StackTarget) -> Option[Blend]:
        """Returns the blend a target edits, the layer's or its effect's."""
        return focused(Blend, self, blend_lens(target))

    def masked(self, target: StackTarget, change: int) -> Outcome[Self]:
        """Changes the mask count of the targeted blend by `change`, never below zero."""
        changed = amended(Blend, self, blend_lens(target), lambda blend: msgspec.structs.replace(blend, masks=max(blend.masks + change, 0)))
        return changed.to_result_with(partial(Fault.of, Reason.ABSENT, type(self), member=target))


@final
class StoredLayer[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Structure of one layer the stack group stores under the layer key, its name, flags, and order held by its layer row."""

    source: Source
    effects: Final[tuple[Entry[R], ...]] = ()
    blend: Blend = Blend()


class TermFiltering(msgspec.Struct, frozen=True, kw_only=True):
    """Term filter a recombined layer builds from its first effect of `record`, reading that effect's inputs and requested passes."""

    record: type[CompositorRecord]
    filter: Callable[[Recombined, Callable[[Key], Expr], NodeGroup], Outcome[TermFilter]]

    def matched(self, layer: StackLayer) -> Option[int]:
        """One-based place of the first effect of the configured record type."""
        return Block.of_seq(enumerate(layer.effects, 1)).filter(lambda pair: isinstance(pair[1].record, self.record)).try_head().map(lambda pair: pair[0])

    def built(self, layer: StackLayer, source: Recombined, luminance: NodeGroup) -> Outcome[Option[TermFilter]]:
        """Builds the filter over the layer's matched entry, reading its inputs under the entry's place."""
        return self.matched(layer).map(lambda index: self.filter(source, lambda key: group_input(item_key(layer.key, EFFECTS, index, key)), luminance).map(Some)).default_value(Ok(NOTHING))


class Selection(msgspec.Struct, frozen=True, kw_only=True):
    """Head entry, its owned stack and record, and the screen's active layer index."""

    entry: bpy.types.SceneCompositorEffect
    tree: bpy.types.NodeTree
    record: LayerStack
    active: int

    @property
    def layer(self) -> Outcome[StackLayer]:
        """Active layer."""
        return self.record.layer(self.active)


class LayerUnit(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One layer of a planned group: weighted content, composite while shown, file parts, and interface panel."""

    content: Expr
    composite: Option[Expr]
    parts: tuple[tuple[str, Expr], ...]
    panel: InterfacePanel


class Switched(bpy.types.PropertyGroup):
    """Owned stack selected by node group name, its items the extension's stacks."""

    stack: Annotated[str, bpy.props.EnumProperty(name="Stack", description="Owned layer stack", items=())]


class Copied(bpy.types.PropertyGroup):
    """One layer of another stack, its items the extension's stacks and the chosen stack's layer rows."""

    stack: Annotated[str, bpy.props.EnumProperty(name="Stack", description="Owned layer stack", items=())]
    layer: Annotated[str, bpy.props.EnumProperty(name="Layer", description="Layer of the chosen stack", items=())]


class NodeKind(bpy.types.PropertyGroup):
    """Source node class to create."""

    node: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Node Type",
            description="Compositor node class of the source",
            items=choices(
                (struct.identifier, struct.name, struct.description)
                for kind in (getattr(bpy.types, name) for name in dir(bpy.types))
                if isinstance(kind, type) and issubclass(kind, bpy.types.CompositorNode) and kind.is_registered_node_type()
                for struct in (kind.bl_rna,)
            ),
        ),
    ]


class LayerEdit(bpy.types.PropertyGroup):
    """Edit of the layer, effect, or mask a target case names by its indices."""

    action: Annotated[str, bpy.props.EnumProperty(name="Edit", items=enum_choices(Edit))]
    kind: Annotated[str, bpy.props.EnumProperty(name="Target", description="Layer, effect, or mask edited", items=case_choices(StackTarget))]
    layer: Annotated[int, bpy.props.IntProperty(name="Layer", description="Bottom-first layer index", min=0)]
    entry: Annotated[int, bpy.props.IntProperty(name="Effect", description="Effect index within the layer", min=0)]
    mask: Annotated[int, bpy.props.IntProperty(name="Mask", description="Mask index within the blend", min=0)]


class OutputChoice(bpy.types.PropertyGroup):
    """Enabled source output chosen for one layer."""

    layer: Annotated[int, bpy.props.IntProperty(name="Layer", description="Bottom-first layer index", min=0)]
    output: Annotated[str, bpy.props.StringProperty(name="Output", description="Source output name")]


class PassSourced(bpy.types.PropertyGroup):
    """View layer output a render pass layer reads."""

    layer: Annotated[str, bpy.props.EnumProperty(name="View Layer", description="Source view layer", items=view_layer_items)]
    output: Annotated[str, bpy.props.StringProperty(name="Pass", description="Render Layers output name", default=IMAGE_OUTPUT)]


class RecombinedSourced(bpy.types.PropertyGroup):
    """View layer and the terms a recombined layer sums."""

    layer: Annotated[str, bpy.props.EnumProperty(name="View Layer", description="Source view layer", items=view_layer_items)]
    recombination: Annotated[str, bpy.props.EnumProperty(name="Sum", description="Light passes or light groups summed into beauty", items=case_choices(Recombination))]


class LayerRow(bpy.types.PropertyGroup):
    """List row of one layer under the layer's name, its order and flags the stack composites by."""

    key: Annotated[str, bpy.props.StringProperty(name="Key", description="Layer key its inputs and nodes sit under", options={"HIDDEN"})]
    visible: Annotated[bool, bpy.props.BoolProperty(name="Visible", description="Composite layer", default=True, options=set())]
    solo: Annotated[bool, bpy.props.BoolProperty(name="Solo", description="Composite soloed layers alone", options=set())]
    matte: Annotated[bool, bpy.props.BoolProperty(name="Matte", description="Track the layer beneath as this layer's matte", options=set())]


class LayerRows(bpy.types.PropertyGroup):
    """Layer rows of one stack, bottom first."""

    layers: Annotated[LayerRowCollection, bpy.props.CollectionProperty(type=LayerRow, name="Layers", description="Layers bottom first")]


class StackView(bpy.types.PropertyGroup):
    """Screen's active layer index, bottom-first layer order."""

    active: Annotated[int, bpy.props.IntProperty(name="Active Layer", description="Bottom-first index of the edited layer", min=0)]


class StackLook(bpy.types.PropertyGroup):
    """Stack preset the scene's head stack takes, its effects mixed by Strength."""

    look: Annotated[str, bpy.props.EnumProperty(name="Stack Look", description="Stack preset the head stack takes", items=())]
    strength: Annotated[int, bpy.props.IntProperty(name="Strength", description="Share each preset effect mixes over its input, in percent", subtype="PERCENTAGE", min=0, max=200, default=100)]


# --- [LENSES] ---------------------------------------------------------------------------

LAYERS: Final[MemberDescriptorType] = LayerStack.__dict__["layers"]
EFFECTS: Final[MemberDescriptorType] = StackLayer.__dict__["effects"]

# --- [SERVICES] -------------------------------------------------------------------------


class LayerStackService(msgspec.Struct, frozen=True, kw_only=True):
    """Layer stacks bound to one extension: offered effects, optional term filter, stored layer map, layer rows, view attachment, and pass flags."""

    # --- [STATE]

    identity: Identity
    rows: OfferedEffects
    filtering: Option[TermFiltering]
    store: Stored[Mapping[Key, StoredLayer]]
    layer_rows: Attached[LayerRows]
    view: Attached[StackView]
    flags: PassFlags

    # --- [SELECTION]

    def head(self, scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]]:
        """Returns the first entry holding an owned stack, with that stack."""
        held = Block.of_seq(scene.compositor_effects).choose(lambda entry: stacked_by(self.identity, entry.node_group).map(lambda tree: (entry, tree))).try_head()
        return held.to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=OWNERSHIP.key))

    def named(self, name: str) -> Outcome[bpy.types.NodeTree]:
        """Returns the owned stack of a node group name."""
        return stacked_by(self.identity, bpy.data.node_groups.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, bpy.data.node_groups, member=name))

    def selected(self, context: bpy.types.Context) -> Outcome[Selection]:
        """Returns head entry, owned stack, record, and screen selection."""
        held = rooted(bpy.types.Scene, context).bind(self.head).bind(lambda found: self.read(found[1]).map(lambda record: (*found, record)))
        return combined(lambda held, active: Selection(entry=held[0], tree=held[1], record=held[2], active=active.active), held, rooted(bpy.types.Screen, context).map(self.view.struct))

    # --- [VALUES]

    def read(self, tree: bpy.types.NodeTree) -> Outcome[LayerStack]:
        """Joins the layer rows with the structure stored on the stack group under each row's key."""
        rows = tuple(self.layer_rows.struct(tree).layers)

        def restacked(stored: Mapping[Key, StoredLayer]) -> LayerStack:
            return LayerStack(
                layers=tuple(
                    StackLayer(key=row.key, name=row.name, visible=row.visible, solo=row.solo, matte=row.matte, source=part.source, effects=part.effects, blend=part.blend)
                    for row in rows
                    for part in option.of_optional(stored.get(row.key)).to_list()
                )
            )

        return self.store.read(tree).map(lambda held: restacked(held.default_value({})))

    def written(self, tree: bpy.types.NodeTree, record: LayerStack) -> Outcome[None]:
        """Stores layer structure by key and moves existing native rows without reassigning their keys."""
        desired = {layer.key: layer for layer in record.layers}

        def ordered(_: None) -> Outcome[None]:
            layers = self.layer_rows.struct(tree).layers
            current = tuple(row.key for row in layers)
            missing = desired.keys() - current

            def added(key: Key) -> None:
                layers.add().key = key

            seq.iter(layers.remove)(index for index in reversed(range(len(current))) if current[index] not in desired)
            seq.iter(added)(filter(missing.__contains__, desired))
            ordered_items((row.key for row in layers), desired, layers.move)
            return accumulated(assigned(row, {("name",): layer.name, ("visible",): layer.visible, ("solo",): layer.solo, ("matte",): layer.matte}) for row, layer in zip(layers, desired.values())).map(
                lambda _: None
            )

        return self.store.write(tree, {key: StoredLayer(source=layer.source, effects=layer.effects, blend=layer.blend) for key, layer in desired.items()}).bind(ordered)

    def rebuilt(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, record: LayerStack, context: bpy.types.Context) -> Outcome[None]:
        """Writes the stack, then rebuilds its graph."""
        return self.written(tree, record).bind(lambda _: self.reconciled(scene, tree, context, record=Some(record))).map(lambda _: None)

    def replaced(self, context: bpy.types.Context, held: Selection, record: LayerStack, active: int) -> Outcome[bool]:
        """Writes the stack and the active layer index when either changed, answering whether one did."""
        match record, active:
            case unchanged, index if unchanged == held.record and index == held.active:
                return Ok(False)
            case _:
                rebuilt = rooted(bpy.types.Scene, context).bind(lambda scene: self.rebuilt(scene, held.tree, record, context))
                return paired(rebuilt, rooted(bpy.types.Screen, context).bind(lambda screen: written(self.view.struct(screen), ("active",), active))).map(lambda _: True)

    def rewritten[V](self, context: bpy.types.Context, held: Selection, kind: type[V], at: Lens, change: Callable[[V], object], active: int) -> Outcome[bool]:
        """Writes the stack with the `kind` value a lens reaches changed."""
        return amended(kind, held.record, at, change).to_result_with(partial(Fault.of, Reason.ABSENT, TITLE, member=active)).bind(lambda record: self.replaced(context, held, record, active))

    def appended(self, context: bpy.types.Context, held: Selection, entry: Entry) -> Outcome[bool]:
        """Appends an effect entry to the active layer."""
        return self.rewritten(context, held, tuple, (LAYERS, held.active, EFFECTS), lambda found: (*found, entry), held.active)

    def moved(self, context: bpy.types.Context, origin: int, target: int) -> Outcome[None]:
        """Moves the layer row at one list row to another, then rebuilds the stack."""

        def move(held: Selection) -> Outcome[None]:
            self.layer_rows.struct(held.tree).layers.move(origin, target)
            return rooted(bpy.types.Scene, context).bind(lambda scene: self.reconciled(scene, held.tree, context)).map(lambda _: None)

        return self.selected(context).bind(move)

    def looked(self, scene: bpy.types.Scene, preset: Valued[LayerStack], strength: int, context: bpy.types.Context) -> Outcome[bool]:
        """Applies the look's structure and weighted values to the head stack, creating the stack when absent."""

        def held() -> Outcome[tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]]:
            return self.head(scene).to_option().map(Ok).default_with(lambda: self.made(scene, context).bind(lambda _: self.head(scene)))

        def placed(weighted: Valued[LayerStack], target: tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]) -> Outcome[bool]:
            entry, tree = target
            values = weighted.captured.map(valued).default_value({})
            return self.read(tree).bind(
                lambda current: (Ok(False) if current == weighted.structure else self.rebuilt(scene, tree, weighted.structure, context).map(lambda _: True)).bind(
                    lambda changed: defaulted(self.identity, entry, values=values, keep=FRAME_KEYS).map(lambda wrote: changed | wrote)
                )
            )

        return self.weighted(preset, strength).bind(lambda desired: held().bind(lambda target: placed(desired, target)))

    def weighted(self, preset: Valued[LayerStack], strength: int, /) -> Outcome[Valued[LayerStack]]:
        """Scales the authored mix of each blendable effect by the look's strength in percent."""
        values = preset.rebased("").map(valued).default_value({})

        def adjusted(place: Key, entry: Entry) -> Outcome[tuple[tuple[Key, Value], ...]]:
            key = item_key(place, Entry.blend, OPACITY.key)
            return self.rows.offering(type(entry.record)).bind(
                lambda row: Ok(()) if row.mix is Mix.REPLACE else typed(float, key, values.get(key, OPACITY.default_value)).map(lambda mix: ((key, mix * strength / 100),))
            )

        return accumulated(adjusted(place, entry) for layer in preset.structure.layers for place, entry in zip(layer.places, layer.effects)).map(
            lambda weights: msgspec.structs.replace(preset, prefix="", values=snapshot(dict(values) | dict(itertools.chain.from_iterable(weights))))
        )

    def previewed(self, scope: ExitStack, source: bpy.types.Scene, target: bpy.types.Scene, preset: Valued[LayerStack], rasters: Option[tuple[Raster, Raster]], /, *, lead: bool) -> Outcome[None]:
        """Stages an image-driven copy of the full layer stack before the target's effects and scopes its data-blocks."""
        record = preset.structure
        missing = tuple(layer.name for layer in record.layers if isinstance(layer.source, RenderPass | Recombined))

        def frame(native: CameraFrame) -> CameraFrame:
            def framed(raster: tuple[Raster, Raster]) -> CameraFrame:
                data, camera = raster
                height, width = data.shape
                bounds = data.bounds
                camera_span = camera.bounds.right - camera.bounds.left
                data_span = bounds.right - bounds.left
                return msgspec.structs.replace(native, aspect=(data_span / width) / ((bounds.top - bounds.bottom) / height), scale=camera_span / data_span)

            return rasters.map(framed).default_value(native)

        def placed(tree: bpy.types.NodeTree) -> Outcome[None]:
            config = PyOpenColorIO.GetCurrentConfig()
            return (
                self
                .written(tree, record)
                .bind(lambda _: self.sources(target, record, tree))
                .bind(lambda found_sources: self.planned(config, target, record, found_sources, tree.session_uid, files=False))
                .bind(lambda desired: reconciled(desired, tree, self.identity))
                .bind(lambda _: added_entry(scope, target, tree, at=Some(int(lead))))
                .bind(
                    lambda entry: (
                        preset
                        .rebased("")
                        .map(lambda values: restored(self.identity, entry, values))
                        .default_value(Ok(False))
                        .bind(lambda _: CameraFrame.of(self.identity, source).map(frame).bind(lambda values: entered(self.identity, entry, values.values)))
                    )
                )
                .map(lambda _: None)
            )

        return (
            Error(Fault.of(Reason.ABSENT, source, member=f"preview render passes for {', '.join(missing)}"))
            if missing
            else new_group(bpy.types.CompositorNodeTree, TITLE)
            .bind(lambda tree: msgspec.structs.replace(OWNERSHIP, saved=Saved.NEVER).owned(self.identity, tree, scope=Some(scope), of=Some(target)))
            .bind(placed)
        )

    def applied(self, context: bpy.types.Context, value: Valued[LayerStack] | Valued[StackLayer] | Valued[Entry]) -> Outcome[bool]:
        """Applies a stack, layer, or effect preset over the selection, then restores captured input values."""

        def valued_restore(prefix: Key, *, changed: bool) -> Outcome[bool]:
            return self.selected(context).bind(
                lambda after: value.rebased(prefix).map(lambda values: restored(self.identity, after.entry, values)).default_value(Ok(False)).map(lambda wrote: changed | wrote)
            )

        def edited(held: Selection) -> Outcome[bool]:
            match value.structure:
                case LayerStack() as stack:
                    return self.replaced(context, held, stack, 0).bind(lambda changed: valued_restore("", changed=changed))
                case StackLayer() as layer:
                    return held.layer.bind(
                        lambda prior: self.rewritten(context, held, StackLayer, (LAYERS, held.active), lambda _: msgspec.structs.replace(layer, key=prior.key), held.active).bind(
                            lambda changed: valued_restore(prior.key, changed=changed)
                        )
                    )
                case Entry() as entry:
                    return held.layer.bind(
                        lambda prior: self.appended(context, held, entry).bind(lambda changed: valued_restore(item_key(prior.key, EFFECTS, len(prior.effects) + 1), changed=changed))
                    )

        return self.selected(context).bind(edited)

    # --- [GRAPHS]

    def stages(self, tree: bpy.types.NodeTree) -> Outcome[tuple[StageTarget, ...]]:
        """Reads CPU targets in layer and effect execution order, retaining each native group instance path."""
        groups = {key: node for key, node in owned(tree, self.identity).items() if isinstance(node, bpy.types.CompositorNodeGroup)}

        def targets(layer: StackLayer) -> Outcome[tuple[StageTarget, ...]]:
            source = option.of_optional(groups.get(layer.node)).bind(lambda node: stacked_by(self.identity, node.node_tree).map(lambda inner: (node, inner)))
            nested = source.map(
                lambda held: self.stages(held[1]).map(
                    lambda found: tuple[StageTarget, ...](
                        ((held[0], *path), row, entry, prepare, dict[tuple[bpy.types.CompositorNodeGroup, ...], tuple[Key, ...]](((held[0], *owner), keys) for owner, keys in gates.items()))
                        for path, row, entry, prepare, gates in found
                    )
                )
            ).default_value(Ok(()))
            entries = accumulated(self.rows.offering(type(entry.record)).map(lambda row: (prefix, row, entry)) for prefix, entry in zip(layer.places, layer.effects)).map(
                lambda found: tuple[StageTarget, ...](
                    ((groups[prefix],), row, entry, prepare, dict[tuple[bpy.types.CompositorNodeGroup, ...], tuple[Key, ...]]((((), (item_key(layer.key, EFFECTS), prefix)),)))
                    for prefix, row, entry in sorted(found, key=lambda held: self.rows.rank(held[1]))
                    for prepare in option.of_optional(entry.record.prepared).to_list()
                )
            )
            return combined(lambda nested_targets, entry_targets: (*nested_targets, *entry_targets), nested, entries)

        return self.read(tree).bind(lambda record: accumulated(map(targets, record.layers))).map(lambda layers: tuple(itertools.chain.from_iterable(layers)))

    def sources(self, scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree) -> Outcome[dict[Key, dict[str, str]]]:
        """Derives enabled outputs for `RenderPass`/`Recombined` layers from `ViewLayer` flags, AOVs, and lightgroups, and inspects `NodeSource` outputs directly on `owned(tree, identity)` with zero scratch `bpy.data.node_groups`."""
        live_nodes = owned(tree, self.identity)

        def layer_outputs(layer: StackLayer) -> Outcome[tuple[Key, dict[str, str]]]:
            match layer.source:
                case RenderPass(layer=name) | Recombined(layer=name):
                    return (
                        option
                        .of_optional(scene.view_layers.get(name))
                        .to_result_with(partial(Fault.of, Reason.ABSENT, scene.view_layers, member=name))
                        .map(lambda view_layer: (layer.node, derived_view_layer_outputs(scene, view_layer, self.flags, live_nodes.get(layer.node))))
                    )
                case NodeSource(node=identifier, output=output):
                    live = live_nodes.get(layer.node)
                    if live is not None:
                        return Ok((layer.node, {socket.name: socket.identifier for socket in live.outputs if socket.enabled}))
                    return subclass(bpy.types.Node, identifier).map(lambda kind: (layer.node, template_outputs(kind, output)))
                case Adjustment():
                    return Ok((layer.node, {}))

        return accumulated(layer_outputs(layer) for layer in record.layers if not isinstance(layer.source, Adjustment)).map(dict[Key, dict[str, str]])

    def reconciled(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, context: bpy.types.Context, *, record: Option[LayerStack] = NOTHING) -> Outcome[bool]:
        """Enables required passes, reconciles the stack graph, arranges changed nodes directly during reconcile, and writes frame inputs."""

        def requests(rec: CompositorRecord, name: str) -> Outcome[tuple[PassRequest, ...]]:
            return option.of_optional(rec.requested).map(lambda request: request(name).map(lambda held: (held,))).default_value(Ok(()))

        def requested(layer: StackLayer) -> Outcome[tuple[PassRequest, ...]]:
            match layer.source:
                case RenderPass(layer=name):
                    return Ok((PassRequest(layer=name),))
                case Recombined(layer=name) as source:
                    filtered = self.filtering.bind(lambda filtering: filtering.matched(layer)).map(lambda index: requests(layer.effects[index - 1].record, name))
                    return filtered.default_value(Ok(())).map(lambda extra: (source.requested(self.flags), *extra))
                case Adjustment() | NodeSource():
                    return Ok(())

        def grouped_lights(layer: StackLayer) -> Outcome[StackLayer]:
            match layer.source:
                case Recombined(layer=name, recombination=LightGroups()) as source:
                    return (
                        option
                        .of_optional(scene.view_layers.get(name))
                        .to_result_with(partial(Fault.of, Reason.ABSENT, scene.view_layers, member=name))
                        .bind(
                            lambda held: called(bpy.ops.scene.view_layer_add_used_lightgroups, {}, override=Some(context.temp_override(scene=scene, view_layer=held))).map(
                                lambda _: msgspec.structs.replace(layer, source=source.synced(tuple(held.lightgroups.keys())))
                            )
                        )
                    )
                case _:
                    return Ok(layer)

        def built(desired: LayerStack, stacked: LayerStack) -> Outcome[bool]:
            return (
                (Ok(None) if stacked == desired else self.written(tree, stacked))
                .bind(lambda _: accumulated(map(requested, stacked.layers)))
                .bind(lambda wanted: required(scene, context, tuple(itertools.chain.from_iterable(wanted))))
                .bind(lambda _: self.sources(scene, stacked, tree))
                .bind(lambda offered: processors.called(PyOpenColorIO.GetCurrentConfig, tree.name).bind(lambda config: self.planned(config, scene, stacked, offered, tree.session_uid)))
                .bind(lambda group: paired(reconciled(group, tree, self.identity), CameraFrame.of(self.identity, scene)))
                .bind(
                    lambda parts: (arrange_tree(tree, self.identity) if any(parts[0]) else Ok(False)).bind(
                        lambda _: accumulated(entered(self.identity, entry, parts[1].values) for entry in scene.compositor_effects if entry.node_group == tree).map(
                            lambda wrote: any(wrote) or any(parts[0])
                        )
                    )
                )
            )

        desired = record.map(Ok).default_with(lambda: self.read(tree))
        return desired.bind(lambda held: accumulated(map(grouped_lights, held.layers)).bind(lambda layers: built(held, msgspec.structs.replace(held, layers=layers))))

    def planned(self, config: PyOpenColorIO.Config, scene: bpy.types.Scene, record: LayerStack, offered: Mapping[Key, Mapping[str, str]], uid: int, *, files: bool = True) -> Outcome[NodeGroup]:
        """Builds every layer and its matte even when its composite is hidden, framed per layer and filed to one multilayer data frame."""
        shown = frozenset(layer.key for layer, _ in record.composited())
        frame = {socket.key: group_input(socket.key) for socket in FRAME}
        aspect, scale = frame[FRAME_ASPECT.key], frame[FRAME_SCALE.key]
        ramp = Expr(kind=bpy.types.ShaderNodeTexGradient, members={"gradient_type": "LINEAR"}, socket="Color", socket_type=bpy.types.NodeSocketColor)
        canvas = with_alpha(ramp, 0.0, masked=True).keyed("canvas")

        def unit(layer: StackLayer, below: Expr, base: Expr, luminance: NodeGroup, lobe: NodeGroup) -> Outcome[LayerUnit]:
            layer_key = layer.key

            def outer(*parts: object) -> Expr:
                return group_input(item_key(layer_key, *parts))

            def entering() -> Outcome[Expr]:
                sockets = offered.get(layer.node, {})
                match layer.source:
                    case Adjustment():
                        return Ok(Expr(kind=bpy.types.NodeReroute, inputs=(("Input", base),), socket="Output", socket_type=bpy.types.NodeSocketColor))
                    case RenderPass(output=output) | NodeSource(output=output) as source:
                        found = option.of_optional(sockets.get(output)).to_result_with(partial(Fault.of, Reason.ABSENT, layer.node, member=output))
                        return combined(lambda found_id, sourced_expr: sourced_expr.at(found_id, bpy.types.NodeSocketColor), found, source_node_expr(layer_key, source, scene))
                    case Recombined() as source:

                        def inner(field: Key) -> Expr:
                            return group_input(item_key(layer_key, StackLayer.source, field))

                        filtered = self.filtering.map(lambda filtering: filtering.built(layer, source, luminance)).default_value(Ok(NOTHING))
                        return joined(
                            lambda filtered_term, sourced_expr: source.recombined(inner, sourced_expr, scene, sockets, self.flags, lobe, filtered_term),
                            filtered,
                            source_node_expr(layer_key, source, scene),
                        )

            def grouped_entry(prefix: Key, entry: Entry) -> Outcome[tuple[Key, CompositorEffect, NodeGroup]]:
                return self.rows.offering(type(entry.record)).bind(lambda row: row.grouped(self.identity, scene, entry, config).map(lambda group: (prefix, row, group)))

            def chained(source: Expr, entries: tuple[tuple[Key, CompositorEffect, NodeGroup], ...]) -> Outcome[Expr]:
                def step(done: Outcome[Expr], held: tuple[Key, CompositorEffect, NodeGroup]) -> Outcome[Expr]:
                    prefix, _, group = held

                    def placed(entering_color: Expr) -> Expr:
                        inputs = relayed(lambda key: entering_color if key == COLOR_INPUT.key else frame[key] if key in frame else group_input(item_key(prefix, key)), group.interface)
                        return switched(group_input(prefix), entering_color, placed_group(group, inputs, COLOR_RESULT.key).keyed(prefix))

                    return done.map(placed)

                ordered_entries = sorted(entries, key=lambda held: self.rows.rank(held[1]))
                return reduce(step, ordered_entries, Ok(source)).map(lambda chain_expr: switched(outer(EFFECTS), source, chain_expr))

            def covered(original: Expr, content: Expr, panel: InterfacePanel) -> Outcome[LayerUnit]:
                keyed_masks = mask_coverage(layer.blend.masks, original, aspect, scale, lambda inner: outer(StackLayer.blend, Blend.masks, inner), config)
                matted = (
                    matte(luminance).map(
                        lambda group: Some(placed_group(group, relayed(lambda inner: below if inner == COLOR_INPUT.key else outer(StackLayer.matte, inner), group.interface), KEY.key))
                    )
                    if layer.matte
                    else Ok(NOTHING)
                )

                def weighed(factors: tuple[Expr, ...]) -> Outcome[LayerUnit]:
                    mask = option.of_optional(reduce(lambda held, factor: held * factor, factors) if factors else None)
                    opacity = outer(StackLayer.blend, OPACITY.key)
                    weight = mask.map(lambda held: math("MULTIPLY", opacity, held)).default_value(opacity)
                    items = ((layer_key, content), *((layer.mask_part, held) for held in mask.to_list()))
                    mixing = mixed_back(layer_key, base, content, outer(StackLayer.blend, MODE.key), weight).map(Some) if layer_key in shown else Ok(NOTHING)
                    return mixing.map(lambda mixed: LayerUnit(content=with_alpha(content, weight, masked=True), composite=mixed, parts=items, panel=panel))

                return joined(lambda keyed_m, matted_m: weighed((*keyed_m.to_list(), *matted_m.to_list())), keyed_masks, matted)

            def transformed(content: Expr) -> Expr:
                space = FrameSpace.of(content, aspect, scale)
                return space.placed(content, space.placement(*(outer(AFFINE_KEY, socket.key) for socket in AFFINE.inputs)))

            def layer_panel(entries: tuple[tuple[Key, CompositorEffect, NodeGroup], ...]) -> InterfacePanel:
                def panel(part: Key, interface: Interface, toggle: Option[bool] = NOTHING) -> InterfacePanel:
                    return InterfacePanel.of(item_key(layer_key, part), interface, name=bpy.path.display_name(part), toggle=toggle)

                def entry_panel(prefix: Key, row: CompositorEffect, group: NodeGroup) -> InterfacePanel:
                    interface = Interface(inputs=tuple(socket for socket in group.interface.inputs if socket.key not in {COLOR_INPUT.key, *frame}), panels=group.interface.panels)
                    return InterfacePanel.of(prefix, interface, name=row.title, toggle=Some(True))

                sourcing = (panel(item_key(StackLayer.source), layer.source.interface),) if isinstance(layer.source, Recombined) else ()
                effects_panel = msgspec.structs.replace(panel(item_key(EFFECTS), Interface(), Some(True)), panels=tuple(itertools.starmap(entry_panel, entries)))
                matting = (panel(item_key(StackLayer.matte), TRACK_MATTE),) if layer.matte else ()
                return InterfacePanel(key=layer_key, name=layer.name, panels=(*sourcing, effects_panel, panel(AFFINE_KEY, AFFINE), panel(item_key(StackLayer.blend), layer.blend.interface), *matting))

            def built_unit(source: Expr, entries: tuple[tuple[Key, CompositorEffect, NodeGroup], ...]) -> Outcome[LayerUnit]:
                return chained(source, entries).map(transformed).bind(lambda content: covered(source, content, layer_panel(entries)))

            return joined(built_unit, entering(), accumulated(map(grouped_entry, layer.places, layer.effects)))

        def folded(luminance: NodeGroup, lobe: NodeGroup) -> Outcome[tuple[tuple[LayerUnit, ...], Expr]]:
            base = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor) if not record.layers or isinstance(record.layers[0].source, Adjustment) else canvas
            return reduce(
                lambda held, layer: held.bind(
                    lambda state: unit(layer, state[0][-1].content if state[0] else canvas, state[1], luminance, lobe).map(lambda made: ((*state[0], made), made.composite.default_value(state[1])))
                ),
                record.layers,
                Ok(((), base)),
            )

        def built_stack(units: tuple[LayerUnit, ...], composite: Expr) -> Outcome[NodeGroup]:
            interface = Interface(inputs=(COLOR_INPUT, *FRAME), outputs=(COLOR_RESULT,), panels=tuple(held.panel for held in units))
            kept = tuple((held.content, *held.composite.to_list(), *(term for _, term in held.parts)) for held in units)
            rooted_terms = tuple(root for held in kept for root in held)
            if not files:
                return built_group(OWNERSHIP.key, interface, {COLOR_RESULT.key: composite.keeping(*rooted_terms)}, bpy.types.CompositorNodeTree, name=Some(TITLE))
            return OutputFormat.exr(Output.DATA, layered=True).bind(lambda output: exported(units, composite, interface, kept, rooted_terms, output))

        def exported(
            units: tuple[LayerUnit, ...], composite: Expr, interface: Interface, roots: tuple[tuple[Expr, ...], ...], rooted_terms: tuple[Expr, ...], output: OutputFormat
        ) -> Outcome[NodeGroup]:
            filed: tuple[tuple[str, Expr], ...] = (
                (COMPOSITE_PART, composite),
                *(item for held in units for item in held.parts),
                *((layer.composite_part, held.composite.default_value(composite)) for layer, held in zip(record.layers, units)),
            )
            members: Members = {Pathed.directory.path: bpy.app.tempdir, Pathed.file_name.path: stack_file(uid), **output.members(("format",))}
            file_node = Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple((str(index), term) for index, (_, term) in enumerate(filed)),
                members=members,
                content=Some(FileItems(items={str(index): FileItem(name=label, socket_type=DATA_TYPES[term.socket_type]) for index, (label, term) in enumerate(filed)})),
            )

            def enframed(group: NodeGroup, claimed: tuple[frozenset[Key], ...]) -> NodeGroup:
                owner = {node: index for index in reversed(range(len(claimed))) for node in claimed[index]}
                ordered_nodes = sorted(group.graph.nodes.items(), key=lambda row: owner.get(row[0], -1))
                partitions = {index: dict(nodes) for index, nodes in itertools.groupby(ordered_nodes, key=lambda row: owner.get(row[0], -1))}
                frames = {f"{layer.key}_frame": FrameNode(members={"label": layer.name}, nodes=partitions.get(index, {})) for index, layer in enumerate(record.layers)}
                return msgspec.structs.replace(group, graph=msgspec.structs.replace(group.graph, nodes={**partitions.get(-1, {}), **frames}))

            backdrop = lowered(bpy.types.CompositorNodeTree, canvas).map(lambda body: frozenset(body.nodes))
            claimed = backdrop.bind(lambda shared: accumulated(lowered(bpy.types.CompositorNodeTree, *held).map(lambda body: frozenset(body.nodes) - shared - {INPUTS}) for held in roots))
            return combined(
                enframed, built_group(OWNERSHIP.key, interface, {COLOR_RESULT.key: composite.keeping(canvas, file_node, *rooted_terms)}, bpy.types.CompositorNodeTree, name=Some(TITLE)), claimed
            )

        return joined(lambda luminance, lobe: folded(luminance, lobe).bind(lambda parts: built_stack(*parts)), luminance_group(config), lobe_group())

    def refreshed(self) -> Outcome[Option[str]]:
        """Reconciles each scene stack, naming the undo step when any changed."""
        return accumulated(
            self.reconciled(scene, tree, bpy.context)
            for scene in bpy.data.scenes
            for tree in dict.fromkeys(tree for entry in scene.compositor_effects for tree in stacked_by(self.identity, entry.node_group).to_list())
        ).map(lambda changed: Some(f"Refresh {TITLE}s") if any(changed) else NOTHING)

    # --- [STACKS]

    def switched(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, context: bpy.types.Context) -> Outcome[None]:
        """Places a scene-owned stack in the head entry and keeps the screen's selection within its layers."""
        with ExitStack() as rollback:

            def copied() -> Outcome[bpy.types.CompositorNodeTree]:
                return typed(bpy.types.CompositorNodeTree, tree, tree.copy()).bind(lambda copy: OWNERSHIP.owned(self.identity, copy, of=Some(scene), scope=Some(rollback)))

            def placed(group: bpy.types.NodeTree) -> Outcome[None]:
                def replaced(held: tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]) -> Outcome[None]:
                    entry, prior = held
                    return written(entry, ("node_group",), group).map(lambda _: rollback.callback(setattr, entry, "node_group", prior)).bind(lambda _: relocated(scene, entry, 0)).map(lambda _: None)

                def selected(view: StackView) -> Outcome[None]:
                    last = max(0, len(self.layer_rows.struct(group).layers) - 1)
                    return written(view, ("active",), last).map(lambda _: None) if view.active > last else Ok(None)

                return (
                    self
                    .head(scene)
                    .to_option()
                    .map(replaced)
                    .default_with(lambda: added_entry(rollback, scene, group, name=Some(TITLE), at=Some(0)).map(lambda _: None))
                    .bind(lambda _: self.reconciled(scene, group, context))
                    .bind(lambda _: root_in(bpy.types.Screen, context).map(self.view.struct).map(selected).default_value(Ok(None)))
                )

            return retained((Ok(tree) if OWNERSHIP.marked(self.identity, tree).bind(lambda mark: mark.of) == Some(scene) else copied()).bind(placed), rollback)

    def made(self, scene: bpy.types.Scene, context: bpy.types.Context) -> Outcome[bpy.types.CompositorNodeTree]:
        """Creates an empty stack and places it in the head entry."""
        return OWNERSHIP.made(
            self.identity,
            partial(new_group, bpy.types.CompositorNodeTree, TITLE),
            filled=lambda group: self.store.write(group, {}).bind(lambda _: self.switched(scene, group, context)).map(lambda _: group),
            of=Some(scene),
        )


# --- [COMMANDS] -------------------------------------------------------------------------


def new_stack(stacking: LayerStackService, call: Call[Empty]) -> Outcome[Answer]:
    """Create layer stack."""
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: stacking.made(scene, call.context)).map(lambda _: Done())


def duplicate_stack(stacking: LayerStackService, call: Call[Empty]) -> Outcome[Answer]:
    """Copy stack with source settings."""

    def copied(scene: bpy.types.Scene, held: tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]) -> Outcome[Answer]:
        with ExitStack() as rollback:
            return retained(
                typed(bpy.types.CompositorNodeTree, held[1], held[1].copy())
                .bind(lambda copy: OWNERSHIP.owned(stacking.identity, copy, of=Some(scene), scope=Some(rollback)))
                .bind(lambda owned_tree: stacking.switched(scene, owned_tree, call.context))
                .map(lambda _: Done()),
                rollback,
            )

    return rooted(bpy.types.Scene, call.context).bind(lambda scene: stacking.head(scene).bind(partial(copied, scene)))


def remove_stack(stacking: LayerStackService, call: Call[Empty]) -> Outcome[Answer]:
    """Remove the stack's scene effect and release its group when no other user holds it."""

    def remove(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, tree: bpy.types.NodeTree) -> Outcome[Done]:
        return (
            catch(scene.compositor_effects.remove, exception=RuntimeError)(entry)
            .map_error(partial(Fault.of, HostReason.REFUSED, tree.name))
            .bind(lambda _: released((tree,) if tree.users == int(tree.use_fake_user) else ()))
            .map(lambda _: Done())
        )

    return rooted(bpy.types.Scene, call.context).bind(lambda scene: stacking.head(scene).bind(lambda held: remove(scene, *held)))


def switch_stack(stacking: LayerStackService, call: Call[Switched]) -> Outcome[Answer]:
    """Edit another stack."""
    return joined(lambda scene, named: stacking.switched(scene, named, call.context), rooted(bpy.types.Scene, call.context), stacking.named(call.properties.stack)).map(lambda _: Done())


def edit_nested_stack(stacking: LayerStackService, call: Call[Empty]) -> Outcome[Answer]:
    """Edit selected layer's stack."""
    inner = stacking.selected(call.context).bind(
        lambda held: held.layer.bind(lambda layer: nested_tree(stacking.identity, held.tree, layer).to_result_with(partial(Fault.of, Reason.ABSENT, TITLE, member=layer.node)))
    )
    return joined(lambda scene, inner_tree: stacking.switched(scene, inner_tree, call.context), rooted(bpy.types.Scene, call.context), inner).map(lambda _: Done())


def clear_layers(stacking: LayerStackService, call: Call[Empty]) -> Outcome[Answer]:
    """Remove every layer."""
    wrote = stacking.selected(call.context).bind(lambda held: stacking.replaced(call.context, held, msgspec.structs.replace(held.record, layers=()), 0))
    return wrote.map(lambda changed: Done() if changed else Unchanged(reason="Stack holds no layers"))


def copy_layer(stacking: LayerStackService, call: Call[Copied]) -> Outcome[Answer]:
    """Copy one layer of another stack."""

    def chosen(group: bpy.types.NodeTree, record: LayerStack) -> Outcome[bool]:
        layer = Block.of_seq(record.layers).filter(lambda held: held.key == call.properties.layer).try_head()
        return layer.to_result_with(partial(Fault.of, Reason.ABSENT, group.name, member=call.properties.layer)).bind(
            lambda picked: insert_layers(stacking, call.context, (partial(copied_layer, stacking, group, picked),))
        )

    return stacking.named(call.properties.stack).bind(
        lambda group: stacking.read(group).bind(lambda record: chosen(group, record)).map(lambda wrote: Done() if wrote else Unchanged(reason=f"{group.name} holds no layers"))
    )


def copy_all_layers(stacking: LayerStackService, call: Call[Switched]) -> Outcome[Answer]:
    """Copy layers of another stack with source settings."""
    return stacking.named(call.properties.stack).bind(
        lambda group: stacking.read(group).bind(
            lambda record: insert_layers(stacking, call.context, tuple(partial(copied_layer, stacking, group, layer) for layer in record.layers)).map(
                lambda wrote: Done() if wrote else Unchanged(reason=f"{group.name} holds no layers")
            )
        )
    )


def add_adjustment_layer(stacking: LayerStackService, call: Call[Empty]) -> Outcome[Answer]:
    """Add layer processing composite beneath."""
    return insert_layers(stacking, call.context, (partial(sourced_layer, bpy.path.display_name(item_key(Adjustment)), Adjustment()),)).map(lambda _: Done())


def add_render_pass_layer(stacking: LayerStackService, call: Call[PassSourced]) -> Outcome[Answer]:
    """Add view layer output."""
    source = RenderPass(layer=call.properties.layer, output=call.properties.output)
    return insert_layers(stacking, call.context, (partial(sourced_layer, f"{source.layer} {source.output}", source),)).map(lambda _: Done())


def add_recombined_layer(stacking: LayerStackService, call: Call[RecombinedSourced]) -> Outcome[Answer]:
    """Add beauty from view layer light."""
    layer, picked = call.properties.layer, call.properties.recombination
    recombination = catch(msgspec.convert, exception=msgspec.ValidationError)({"kind": picked}, Recombination.__value__).map_error(partial(Fault.of, HostReason.REFUSED, picked))
    return recombination.bind(lambda chosen: insert_layers(stacking, call.context, (partial(sourced_layer, layer, Recombined(layer=layer, recombination=chosen)),))).map(lambda _: Done())


def add_node_layer(stacking: LayerStackService, call: Call[NodeKind]) -> Outcome[Answer]:
    """Add source node at first enabled output."""
    return subclass(bpy.types.Node, call.properties.node).bind(lambda kind: insert_layers(stacking, call.context, (partial(noded_layer, stacking, kind, Ok),))).map(lambda _: Done())


def add_nested_stack(stacking: LayerStackService, call: Call[Switched]) -> Outcome[Answer]:
    """Add stack as source."""
    return (
        stacking
        .named(call.properties.stack)
        .bind(lambda group: insert_layers(stacking, call.context, (partial(noded_layer, stacking, bpy.types.CompositorNodeGroup, lambda node: group_set(node, group)),)))
        .map(lambda _: Done())
    )


def add_media(stacking: LayerStackService, call: Call[Empty]) -> Outcome[Answer]:
    """Add image or movie files."""
    images = accumulated(loaded(str(path), Tag()) for path in call.paths)
    return images.bind(
        lambda found: insert_layers(stacking, call.context, tuple(partial(noded_layer, stacking, bpy.types.CompositorNodeImage, partial(written, path=("image",), value=image)) for image in found))
    ).map(lambda _: Done())


def select_output(stacking: LayerStackService, call: Call[OutputChoice]) -> Outcome[Answer]:
    """Set layer source output."""
    index, output = call.properties.layer, call.properties.output

    def chosen(held: Selection, layer: StackLayer) -> Outcome[bool]:
        match layer.source:
            case RenderPass() | NodeSource() as source:
                return stacking.rewritten(call.context, held, object, (LAYERS, index, StackLayer.source), lambda _: msgspec.structs.replace(source, output=output), index)
            case _:
                return Ok(False)

    wrote = stacking.selected(call.context).bind(lambda held: held.record.layer(index).bind(lambda layer: chosen(held, layer)))
    return wrote.map(lambda changed: Done() if changed else Unchanged(reason=f"Layer reads {output}"))


def add_mask(stacking: LayerStackService, call: Call[LayerEdit]) -> Outcome[Answer]:
    """Add mask to layer or effect blend."""
    return joined(
        lambda targeted, selected: selected.record.masked(targeted, 1).bind(lambda record: stacking.replaced(call.context, selected, record, targeted.layer)),
        targeted_edit(call.properties),
        stacking.selected(call.context),
    ).map(lambda _: Done())


def edit_layer(stacking: LayerStackService, call: Call[LayerEdit]) -> Outcome[Answer]:
    """Remove, duplicate, move, or reset a layer, effect, or mask, its input values following it."""
    identity, context, edit = stacking.identity, call.context, Edit[call.properties.action]

    def structural(scene: bpy.types.Scene, held: Selection, target: StackTarget) -> Outcome[tuple[bool, Order]]:
        done = held.record.edited(edit, target, lambda record: stacking.rows.offering(type(record)).bind(lambda row: row.seeded(scene)))
        return done.bind(lambda parts: stacking.replaced(context, held, parts[0], parts[1]).map(lambda changed: (changed, parts[2])))

    def reindexed(scene: bpy.types.Scene, held: Selection, target: StackTarget, base: Key, count: int) -> Outcome[bool]:
        def placed(captures: tuple[Snapshot, ...], new: int, old: Option[int]) -> Outcome[bool]:
            at = item_key(base, new + 1)
            return old.map(lambda prior: restored(identity, held.entry, rebased(captures[prior], item_key(base, prior + 1), at))).default_with(lambda: defaulted(identity, held.entry, at))

        def moved(captures: tuple[Snapshot, ...], done: tuple[bool, Order]) -> Outcome[bool]:
            return accumulated(placed(captures, new, old) for new, old in enumerate(done[1]) if old != Some(new)).map(lambda wrote: done[0] or any(wrote))

        captures = accumulated(captured(identity, held.entry, item_key(base, position + 1)) for position in range(count))
        return captures.bind(lambda found: structural(scene, held, target).bind(lambda done: moved(found, done)))

    def duplicated(held: Selection, layer: StackLayer) -> Outcome[bool]:
        def copied(values: Snapshot, after: Selection) -> Outcome[bool]:
            return after.layer.bind(lambda made: restored(identity, after.entry, rebased(values, layer.key, made.key)))

        return captured(identity, held.entry, layer.key).bind(
            lambda values: insert_layers(stacking, context, (partial(copied_layer, stacking, held.tree, layer),)).bind(
                lambda changed: stacking.selected(context).bind(lambda after: copied(values, after)).map(lambda _: changed)
            )
        )

    def applied(scene: bpy.types.Scene, held: Selection, target: StackTarget) -> Outcome[bool]:
        within = held.record.layer
        match target:
            case LayerAt(layer=index) if edit is Edit.DUPLICATE:
                return within(index).bind(lambda layer: duplicated(held, layer))
            case LayerAt(layer=index) if edit is Edit.RESET:
                return within(index).bind(lambda layer: structural(scene, held, target).bind(lambda done: defaulted(identity, held.entry, layer.key).map(lambda wrote: done[0] | wrote)))
            case LayerAt():
                return structural(scene, held, target).map(lambda done: done[0])
            case EffectAt(layer=index):
                return within(index).bind(lambda layer: reindexed(scene, held, target, item_key(layer.key, EFFECTS), len(layer.effects)))
            case LayerMaskAt(layer=index):
                return within(index).bind(lambda layer: reindexed(scene, held, target, item_key(layer.key, StackLayer.blend, Blend.masks), layer.blend.masks))
            case EffectMaskAt(layer=index, entry=entry):
                blend = held.record.blended(target).to_result_with(partial(Fault.of, Reason.ABSENT, TITLE, member=entry))
                return joined(lambda slot, blend_val: reindexed(scene, held, target, item_key(slot.key, EFFECTS, entry + 1, Entry.blend, Blend.masks), blend_val.masks), within(index), blend)

    return joined(applied, rooted(bpy.types.Scene, context), stacking.selected(context), targeted_edit(call.properties)).map(
        lambda changed: Done() if changed else Unchanged(reason=f"{bpy.path.display_name(edit.name.lower())} changes nothing")
    )


def add_effect_to_layer(stacking: LayerStackService, call: Call[Choice]) -> Outcome[Answer]:
    """Add chosen effect to selected layer."""
    return joined(
        lambda record, selected: stacking.appended(call.context, selected, Entry(record=record)),
        stacking.rows.offering(call.properties.kind).bind(lambda found: rooted(bpy.types.Scene, call.context).bind(found.seeded)),
        stacking.selected(call.context),
    ).map(lambda _: Done())


STACK_COMMANDS: Final = (duplicate_stack, switch_stack, edit_nested_stack, copy_layer, copy_all_layers, clear_layers, remove_stack)
LAYER_SOURCES: Final = (add_adjustment_layer, add_render_pass_layer, add_recombined_layer, add_node_layer, add_nested_stack, add_media)

# --- [EXTENSION] ------------------------------------------------------------------------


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
        return tuple(row for row in self.rows.rows if self.before.map(lambda before: self.rows.rank(row) < self.rows.rank(before)).default_value(value=True))

    @cached_property
    def refresh(self) -> Resource[Callable[[], None]]:
        """Deferred refresh of every stack of an extension."""
        return Resource[Callable[[], None]](made=lambda identity: identity.scheduler.deferred(lambda: self.bound(identity).bind(LayerStackService.refreshed)))

    @cached_property
    def operating(self) -> Resource[Mapping[object, Command]]:
        """Mapping of every stack command an extension registers, built once per extension."""
        return Resource[Mapping[object, Command]](made=lambda identity: nullcontext(self.operators(identity)))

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
                        Icons.value(identity, Some("X")).default_value(NOTHING).map(lambda value: value(UNPICKED, CLEAR)).default_value(0),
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

    # --- [COMMANDS]

    def command[T: bpy.types.PropertyGroup](self, body: Callable[[LayerStackService, Call[T]], Outcome[Answer]], form: type[T], invoke: Option[Invoke[T]] = NOTHING) -> tuple[object, Command]:
        """Returns a stack command body with the operator running it over the calling extension's stacking."""
        return body, Operator[T](form=form, run=BoundBody(self.bound, body), invoke=invoke)

    def operators(self, identity: Identity) -> Mapping[object, Command]:
        """Builds the operator of every stack command once for an extension."""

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
                self.command(new_stack, Empty),
                self.command(duplicate_stack, Empty),
                self.command(switch_stack, switched, Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup)))),
                self.command(edit_nested_stack, Empty),
                self.command(copy_layer, copied, Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog)))),
                self.command(copy_all_layers, switched, Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup)))),
                self.command(clear_layers, Empty),
                self.command(remove_stack, Empty),
                self.command(add_adjustment_layer, Empty),
                self.command(add_render_pass_layer, PassSourced, Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog)))),
                self.command(add_recombined_layer, RecombinedSourced, Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog)))),
                self.command(add_node_layer, NodeKind, Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup)))),
                self.command(add_nested_stack, switched, Some(Popup(partial(bpy.types.WindowManager.invoke_search_popup)))),
                self.command(add_media, Empty, Some(Open[Empty](extensions=lambda _: MEDIA_EXTENSIONS))),
                self.command(select_output, OutputChoice),
                self.command(add_mask, LayerEdit),
                self.command(edit_layer, LayerEdit),
                self.command(add_effect_to_layer, chosen),
            ))
        )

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

        def layered(stacking: LayerStackService, config: PyOpenColorIO.Config, view: DisplayView) -> Outcome[Document]:
            stack_identity = stacking.identity
            number = (
                Block
                .of_seq(frame.parts.values())
                .try_head()
                .bind(lambda part: option.of_optional(try_downcast(str, part.getattribute("Frame", OpenImageIO.TypeString))))
                .to_result_with(partial(Fault.of, Reason.ABSENT, frame.path, member="Frame"))
                .bind(lambda text: catch(int, exception=ValueError)(text).map_error(partial(Fault.of, HostReason.REFUSED, frame.path)))
            )

            def read_tree(tree: bpy.types.NodeTree, record: LayerStack, at: int, valued_reader: Callable[[Key], Outcome[Value]]) -> Outcome[tuple[DocumentLayers, NDArray[numpy.float32]]]:
                shown = frozenset(layer.key for layer, _ in record.composited())
                nodes = owned(tree, stack_identity)
                path = (
                    Block
                    .of_seq(nodes.values())
                    .choose(lambda node: option.of_optional(try_downcast(bpy.types.CompositorNodeOutputFile, node)))
                    .try_head()
                    .bind(lambda node: option.of_optional(node.format).bind(extension).map(lambda suffix: Path(bpy.path.abspath(node.directory)) / f"{stack_file(tree.session_uid, Some(at))}{suffix}"))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, tree.nodes, member=bpy.types.CompositorNodeOutputFile))
                )

                def planes(file: Multilayer) -> Outcome[tuple[DocumentLayers, NDArray[numpy.float32]]]:
                    layers_by_name = {layer.name: layer for layer in reversed(file.layers)}

                    def raw(name: str) -> Outcome[NDArray[numpy.float32]]:
                        found = option.of_optional(layers_by_name.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member=name))
                        return found.bind(lambda layer: file.plane(layer, layer.channels))

                    def color(name: str) -> Outcome[tuple[NDArray[Coded], NDArray[Coded]]]:
                        return raw(name).bind(lambda pixels: view.form(config, pixels)).map(unassociated).bind(lambda pixels: paired(depth.coded(pixels[..., :3]), depth.coded(pixels[..., 3])))

                    def blend(layer: StackLayer) -> Outcome[tuple[object, float]]:
                        read = partial(item_key, layer.key, StackLayer.blend)
                        return paired(valued_reader(read(MODE.key)), valued_reader(read(OPACITY.key)).bind(partial(typed, float, layer.key)))

                    def each(layer: StackLayer) -> Outcome[PixelLayer | LayerGroup]:
                        visible = layer.key in shown

                        def grouped(inner: bpy.types.NodeTree) -> Outcome[LayerGroup]:
                            return joined(
                                lambda inner_record, mode: read_tree(inner, inner_record, at, partial(grouped_value, stack_identity, inner, nodes[layer.node])).map(
                                    lambda held: LayerGroup(name=layer.name, layers=held[0], mode=photoshop(str(mode[0])), opacity=mode[1], visible=visible)
                                ),
                                stacking.read(inner),
                                blend(layer),
                            )

                        def pictured() -> Outcome[PixelLayer]:
                            mask = raw(layer.mask_part).bind(lambda pixels: depth.coded(pixels[..., 0])).map(Some) if layer.blend.masks or layer.matte else Ok(NOTHING)
                            return combined(
                                lambda alpha, mask_val, mode: PixelLayer(
                                    name=layer.name, color=alpha[0], alpha=alpha[1], mask=mask_val, mode=photoshop(str(mode[0])), opacity=mode[1], visible=visible
                                ),
                                color(layer.key),
                                mask,
                                blend(layer),
                            )

                        match layer.source:
                            case Adjustment():
                                return color(layer.composite_part).map(lambda codes: PixelLayer(name=layer.name, color=codes[0], alpha=codes[1], visible=visible))
                            case _:
                                return nested_tree(stack_identity, tree, layer).filter(lambda _: layer.plain).map(grouped).default_with(pictured)

                    return paired(accumulated(each(layer) for layer in record.layers), raw(COMPOSITE_PART).bind(lambda pixels: view.form(config, pixels)).map(unassociated))

                return path.bind(Multilayer.read).bind(planes)

            def composed(entry: bpy.types.SceneCompositorEffect, tree: bpy.types.NodeTree, record: LayerStack, at: int) -> Outcome[Document]:
                density = scene.render.ppm_factor / scene.render.ppm_base
                space = view.colorspace(config).to_result_with(partial(Fault.of, Reason.ABSENT, config, member=f"{view.display}/{view.view}"))
                return joined(
                    lambda layered_doc, space_obj: depth.coded(layered_doc[1]).map(
                        lambda composite: Document(layers=layered_doc[0], composite=composite, colorspace=space_obj.getName(), density=density)
                    ),
                    read_tree(tree, record, at, partial(entry_value, stack_identity, entry)),
                    space,
                )

            return stacking.head(scene).bind(lambda held: joined(partial(composed, held[0], held[1]), stacking.read(held[1]), number))

        return joined(
            lambda bound_service, view_opt, config: layered(bound_service, config, view_opt.default_with(lambda: viewed(scene))),
            self.bound(identity),
            self.view(identity, scene),
            ocio_called(PyOpenColorIO.GetCurrentConfig, frame.path),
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
            handlers: tuple[Declaration, ...] = (
                UnitHandler(handlers=bpy.app.handlers.load_post, body=updated_scenes),
                *(Subscription(owner=owner, setting=prop, body=updated_scenes) for owner, prop in (*FRAMING.reads, *WATCHED_PROPS)),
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
                lambda held: pick(held).bind(lambda found: captured(stacking.identity, held.entry, found[1]).map(lambda values: Valued(structure=found[0], values=values, prefix=found[1])))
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
            stacking.identity.telemetry.faulted(stacking.selected(context).bind(lambda held: self.draw_edit_button(layout, stacking.identity, edit, LayerAt(layer=held.active))))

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

        def mask(target_layout: bpy.types.UILayout, target: LayerAt | EffectAt) -> None:
            masking = operators[add_mask]
            identity.telemetry.faulted(operator_button(target_layout, identity, Placement(masking, msgspec.to_builtins(target)), {"text": masking.title, "icon": "MOD_MASK"}))

        def detail(held: Selection, layer: StackLayer) -> None:
            nodes, sockets, places = owned(held.tree, identity), InterfaceKeys.of(held.tree, identity).sockets, layer.places

            def widgets(target_layout: bpy.types.UILayout, prefix: Key, inner: tuple[Key, ...]) -> None:
                keys = frozenset(key for key in (*nodes, *sockets) if key.startswith(f"{prefix}_") and not any(key.startswith(f"{nested}_") for nested in inner))
                node_editors(target_layout, (node for key, node in nodes.items() if key in keys))
                seq.iter(identity.telemetry.faulted)(
                    interface_input(held.entry, identifier).map(lambda owner: target_layout.prop(owner, "value")) for key, identifier in sockets.items() if key in keys
                )

            def effected(call: tuple[EffectAt, Key, Entry]) -> None:
                at, place, entry = call
                header, body = layout.panel(f"{place}_{held.tree.session_uid}", default_closed=False)
                header.label(text=titled(type(entry.record)))
                edits_row(header, at)
                match body:
                    case bpy.types.UILayout() as inner:
                        widgets(inner, place, ())
                        mask(inner, at)
                        seq.iter(partial(edits_row, inner))(EffectMaskAt(layer=at.layer, entry=at.entry, mask=index) for index in range(entry.blend.masks))
                    case None:
                        pass

            at = LayerAt(layer=held.active)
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
            seq.iter(partial(edits_row, layout))(LayerMaskAt(layer=at.layer, mask=index) for index in range(layer.blend.masks))
            seq.iter(effected)((EffectAt(layer=at.layer, entry=index), place, entry) for index, (place, entry) in enumerate(zip(places, layer.effects)))

        listing(layout, holder, context)

        match stacking.selected(context):
            case Ok(Selection(layer=Ok(layer)) as held):
                detail(held, layer)
                adding(layout, holder, context)
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def blend_lens(target: StackTarget) -> Lens:
    """Lens reaching the blend a target edits, the layer's or its effect's."""
    match target:
        case LayerAt(layer=layer) | LayerMaskAt(layer=layer):
            return (LAYERS, layer, StackLayer.blend)
        case EffectAt(layer=layer, entry=entry) | EffectMaskAt(layer=layer, entry=entry):
            return (LAYERS, layer, EFFECTS, entry, Entry.blend)


def stack_file(uid: int, frame: Option[int] = NOTHING) -> str:
    """Returns the File Output name of a stack group's multilayer frame."""
    return f"{OWNERSHIP.key}_{uid}_{frame.map(lambda number: str(number).zfill(4)).default_value('####')}"


def stacked_by(identity: Identity, tree: bpy.types.NodeTree | None, /) -> Option[bpy.types.NodeTree]:
    """Returns a node group when it holds the stack ownership mark."""
    return option.of_optional(tree).filter(lambda group: OWNERSHIP.marked(identity, group).is_some())


def nested_tree(identity: Identity, tree: bpy.types.NodeTree, layer: StackLayer) -> Option[bpy.types.NodeTree]:
    """Returns the owned stack of a layer's source group node."""
    match owned(tree, identity).get(layer.node):
        case bpy.types.CompositorNodeGroup(node_tree=inner):
            return stacked_by(identity, inner)
        case _:
            return NOTHING


def derived_view_layer_outputs(scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, flags: PassFlags, live_node: bpy.types.Node | None = None) -> dict[str, str]:
    """Derives enabled Render Layers output names purely from `ViewLayer` pass flags, AOVs, lightgroups, and active engine without creating scratch datablocks."""
    engine = str(scene.render.engine)
    crypto_depth = (min(16, view_layer.pass_cryptomatte_depth) + 1) // 2

    def flag_active(owner: type[Struct], descriptor_owner: RnaPath, identifier: str) -> bool:
        if engine == "BLENDER_WORKBENCH":
            return (owner is bpy.types.ViewLayer or not descriptor_owner) and identifier in WORKBENCH_PASS_FLAGS
        if owner is bpy.types.ViewLayer or not descriptor_owner:
            if engine == "BLENDER_EEVEE":
                return identifier not in EEVEE_EXCLUDED_FLAGS
            if engine == "CYCLES":
                return identifier not in CYCLES_EXCLUDED_FLAGS
            return True
        head = descriptor_owner[0]
        if head == "eevee":
            return engine == "BLENDER_EEVEE" and identifier not in EEVEE_EXCLUDED_FLAGS
        if head == "cycles":
            return engine == "CYCLES" and identifier not in CYCLES_EXCLUDED_FLAGS
        return True

    def pass_names(identifier: str, prop_name: str) -> tuple[str, ...]:
        if identifier in CORE_PASS_NAMES:
            return CORE_PASS_NAMES[identifier]
        if identifier in CRYPTO_PREFIXES:
            prefix = CRYPTO_PREFIXES[identifier]
            return tuple(f"{prefix}{index:02d}" for index in range(crypto_depth))
        if engine == "BLENDER_EEVEE" and identifier in EEVEE_PASS_NAMES:
            return (EEVEE_PASS_NAMES[identifier],)
        return (prop_name,)

    flag_outputs = tuple(
        name
        for owner, flag in flags.every
        if flag_active(owner, flag.owner, flag.prop.identifier)
        for held in flag.owner_of(view_layer).to_list()
        if flag.read(held) is True
        for name in pass_names(flag.prop.identifier, flag.prop.name)
    )
    eevee_denoising = (
        ("Denoising Depth", "Denoising Normal", "Denoising Roughness", "Denoising Diffuse Albedo", "Denoising Specular Albedo")
        if engine == "BLENDER_EEVEE" and view_layer.eevee.denoising_store_passes
        else ()
    )
    cycles_layer = struct_at(view_layer, ("cycles",)).to_optional() if engine == "CYCLES" else None
    cycles_scene = struct_at(scene, ("cycles",)).to_optional() if engine == "CYCLES" else None
    cycles_denoising = (
        *(("Noisy Image",) if cycles_scene is not None and cycles_layer is not None and getattr(cycles_scene, "use_denoising", False) and getattr(cycles_layer, "use_denoising", False) else ()),
        *(
            ("Noisy Shadow Catcher",)
            if cycles_scene is not None
            and cycles_layer is not None
            and getattr(cycles_scene, "use_denoising", False)
            and getattr(cycles_layer, "use_denoising", False)
            and getattr(cycles_layer, "use_pass_shadow_catcher", False)
            else ()
        ),
        *(
            ("Denoising Albedo", "Denoising Specular Albedo", "Denoising Normal", "Denoising Roughness", "Denoising Depth")
            if cycles_layer is not None and getattr(cycles_layer, "denoising_store_passes", False)
            else ()
        ),
        *(
            ("Denoising Backward Motion", "Denoising Specular Motion")
            if cycles_layer is not None
            and getattr(cycles_layer, "denoising_store_passes", False)
            and getattr(cycles_layer, "denoising_store_motion_passes", False)
            and not (scene.render.use_motion_blur and view_layer.use_motion_blur)
            else ()
        ),
    )
    aov_outputs = () if engine == "BLENDER_WORKBENCH" else tuple(aov.name for aov in view_layer.aovs if aov.is_valid and aov.name)
    lightgroup_outputs = () if engine == "BLENDER_WORKBENCH" else tuple(f"Combined_{group.name}" for group in view_layer.lightgroups if group.name)
    live_outputs = (
        {socket.name: socket.identifier for socket in (live_node.outputs or ()) if socket.enabled}
        if isinstance(live_node, bpy.types.CompositorNodeRLayers) and live_node.scene == scene and live_node.layer == view_layer.name
        else {}
    )
    derived = {name: name for name in (*flag_outputs, *eevee_denoising, *cycles_denoising, *aov_outputs, *lightgroup_outputs)}
    return {**derived, **live_outputs}


def template_outputs(kind: type[bpy.types.Node], requested_output: str) -> dict[str, str]:
    """Reads static `output_template(index)` sockets on a node class without allocating any datablock."""
    template_fn = getattr(kind, "output_template", None)
    if callable(template_fn):
        templates = tuple(itertools.takewhile(lambda item: item is not None, (template_fn(index) for index in itertools.count())))
        found = {template.name: template.identifier for template in templates if template is not None and template.name}
        if found:
            return found
    return {requested_output: requested_output}


def source_node_expr(key: Key, source: RenderPass | NodeSource | Recombined, scene: bpy.types.Scene) -> Outcome[Expr]:
    """Builds the source node of the layer under `key` at default settings."""
    node = item_key(key, StackLayer.source)
    match source:
        case RenderPass(layer=name) | Recombined(layer=name):
            return Ok(Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene), "layer": name}, key=Some(node)))
        case NodeSource(node=identifier):
            return subclass(bpy.types.Node, identifier).map(lambda kind: Expr(kind=kind, key=Some(node)))


def insert_layers(stacking: LayerStackService, context: bpy.types.Context, layers: tuple[Callable[[ExitStack, bpy.types.NodeTree, Key], Outcome[StackLayer]], ...]) -> Outcome[bool]:
    """Inserts layers after the active layer under fresh keys."""

    def insert(held: Selection) -> Outcome[bool]:
        keys, at = tuple(itertools.islice(held.record.fresh(), len(layers))), min(held.active + 1, len(held.record.layers))

        with ExitStack() as rollback:
            added = accumulated(layer(rollback, held.tree, key) for layer, key in zip(layers, keys))
            return retained(
                added.bind(
                    lambda made: stacking.replaced(
                        context, held, msgspec.structs.replace(held.record, layers=(*held.record.layers[:at], *made, *held.record.layers[at:])), at + len(made) - 1 if made else held.active
                    )
                ),
                rollback,
            )

    return stacking.selected(context).bind(insert)


def sourced_layer(name: str, source: Source, _scope: ExitStack, _tree: bpy.types.NodeTree, key: Key) -> Outcome[StackLayer]:
    """Layer under key whose source no node holds."""
    return Ok(StackLayer(key=key, name=name, source=source))


def copied_layer(stacking: LayerStackService, source: bpy.types.NodeTree, layer: StackLayer, scope: ExitStack, tree: bpy.types.NodeTree, key: Key) -> Outcome[StackLayer]:
    """Copy of a layer of the `source` stack under key, with the settings of its source node there."""
    copy = msgspec.structs.replace(layer, key=key)
    return accumulated(
        Snapshot.capture(node).bind(
            lambda snapshot_val: tracked(scope, tree.nodes.remove, created(tree, type(node))).bind(
                lambda made: snapshot_val.apply(made).outcome.bind(lambda _: Mark(key=copy.node).write(stacking.identity, made))
            )
        )
        for node in option.of_optional(owned(source, stacking.identity).get(layer.node)).to_list()
    ).map(lambda _: copy)


def noded_layer(
    stacking: LayerStackService, kind: type[bpy.types.Node], setup: Callable[[bpy.types.Node], Outcome[object]], scope: ExitStack, tree: bpy.types.NodeTree, key: Key
) -> Outcome[StackLayer]:
    """Layer of a new owned source node set up by `setup`, reading the node's first enabled output."""

    def first(node: bpy.types.Node) -> Outcome[StackLayer]:
        output = Block.of_seq(node.outputs).filter(lambda socket: socket.enabled).try_head().to_result_with(partial(Fault.of, Reason.ABSENT, kind, member="outputs"))
        return output.map(lambda socket: StackLayer(key=key, name=node.bl_label, source=NodeSource(node=node.bl_idname, output=socket.name)))

    return tracked(scope, tree.nodes.remove, created(tree, kind)).bind(
        lambda node: Mark(key=item_key(key, StackLayer.source)).write(stacking.identity, node).bind(lambda _: setup(node)).bind(lambda _: first(node))
    )


def targeted_edit(properties: LayerEdit) -> Outcome[StackTarget]:
    """Decodes the target case an edit's properties name."""
    return converted_value({"kind": properties.kind, "layer": properties.layer, "entry": properties.entry, "mask": properties.mask}, StackTarget, properties)


def draw_presets(stacking: LayerStackService, creating: Command, listings: tuple[tuple[Listed, RowDraw], ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
    """Draws the preset listing of each held stack, layer, or effect, or New Stack when no stack exists."""
    stacking.identity.telemetry.faulted(
        rooted(bpy.types.Scene, context).bind(stacking.head).map(lambda _: None).or_else_with(lambda _: operator_button(layout, stacking.identity, Placement(creating), {"text": creating.title}))
    )
    seq.iter(lambda draw: draw(layout, holder, context))(draw for listing, draw in listings if listing.current(context).is_ok())


# --- [COMPOSITION] ----------------------------------------------------------------------

VIEW: Final = Attachment(key=f"{OWNERSHIP.key}_view", form=StackView, owner=bpy.types.Screen)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "AFFINE",
    "COMPOSITE_PART",
    "EFFECTS",
    "LAYERS",
    "OWNERSHIP",
    "PINNED",
    "TITLE",
    "VIEW",
    "Adjustment",
    "Copied",
    "Edit",
    "EffectAt",
    "EffectMaskAt",
    "LayerAt",
    "LayerEdit",
    "LayerMaskAt",
    "LayerRow",
    "LayerRows",
    "LayerStack",
    "LayerStackExtension",
    "LayerStackService",
    "NodeKind",
    "NodeSource",
    "Order",
    "OutputChoice",
    "PassSourced",
    "RecombinedSourced",
    "RenderPass",
    "Selection",
    "Source",
    "StackLayer",
    "StackLook",
    "StackTarget",
    "StackView",
    "StageTarget",
    "StoredLayer",
    "Switched",
    "TermFiltering",
    "add_adjustment_layer",
    "add_effect_to_layer",
    "add_mask",
    "add_media",
    "add_nested_stack",
    "add_node_layer",
    "add_recombined_layer",
    "add_render_pass_layer",
    "clear_layers",
    "copy_all_layers",
    "copy_layer",
    "duplicate_stack",
    "edit_layer",
    "edit_nested_stack",
    "nested_tree",
    "new_stack",
    "remove_stack",
    "select_output",
    "stack_file",
    "stacked_by",
    "switch_stack",
]
