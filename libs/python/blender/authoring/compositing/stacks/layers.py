"""Layer stack structure, source cases, and edits."""

from collections.abc import Callable, Iterator
from enum import Enum
from functools import partial
import itertools
from types import MemberDescriptorType
from typing import Final, final, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.compositing.effects.entries import Pinned, StackEnd, Toward
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.operations.blending import Blend
from rasm.compositing.render_layers.recombination import Recombined
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.nodes.interfaces.records import item_key
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.lenses import Lens
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE_OUTPUT: Final = "Image"
COMPOSITE_PART: Final = "Composite"
OWNERSHIP: Final = Ownership(kind=bpy.types.CompositorNodeTree, key="layer_stack", persistence=Persistence.FAKE_USER, single=False)
TITLE: Final = bpy.path.display_name(OWNERSHIP.key)
PINNED: Final = Pinned(ownership=OWNERSHIP, edge=StackEnd.HEAD)

# --- [TYPES] ----------------------------------------------------------------------------

type Order = tuple[Option[int], ...]
type Source = Adjustment | RenderPass | NodeSource | Recombined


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


class StackTarget(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Layer, optional effect of that layer, and optional mask of the selected blend."""

    layer: int
    entry: int | None = None
    mask: int | None = None

    @property
    def blend(self) -> Lens:
        """Lens reaching the blend addressed by this layer and optional effect."""
        return Lens((LAYERS, self.layer, StackLayer.blend) if self.entry is None else (*effects_lens(self.layer), self.entry, Entry.blend))

    def prefix(self, layer: Identifier, /) -> Identifier:
        """Input key prefix of the collection an edit reorders."""
        match self.entry, self.mask:
            case None, None:
                return layer
            case _, None:
                return item_key(layer, EFFECTS)
            case None, _:
                return item_key(layer, StackLayer.blend, Blend.masks)
            case entry, _:
                return item_key(layer, EFFECTS, entry + 1, Entry.blend, Blend.masks)


@final
class StackLayer[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True):
    """Source through compositor effects and placement, blended over the layers beneath, its values held by the stack group's inputs."""

    key: str
    name: str
    source: Source
    _effects: tuple[Entry[R], ...] = msgspec.field(default=(), name="effects")
    blend: Blend = Blend()
    matte: bool = False
    visible: bool = True
    solo: bool = False

    @property
    def effects(self) -> tuple[Entry[R], ...]:
        """Effects applied to the layer in stack order."""
        return self._effects

    @property
    def node(self) -> Identifier:
        """Key of the layer's owned source node."""
        return item_key(self.key, StackLayer.source)

    @property
    def places(self) -> tuple[Identifier, ...]:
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


EFFECTS: Final[Identifier] = StackLayer.effects.__name__


@final
class LayerStack[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True):
    """Layers ordered bottom first over a transparent frame, the list drawing them top first."""

    _layers: tuple[StackLayer[R], ...] = msgspec.field(default=(), name="layers")

    @property
    def layers(self) -> tuple[StackLayer[R], ...]:
        """Layers in bottom-first order."""
        return self._layers

    def composited(self) -> tuple[tuple[StackLayer[R], Option[StackLayer[R]]], ...]:
        """Selects visible layers under solo, leaving out layers used as mattes by participating layers."""
        soloed = any(layer.solo for layer in self.layers)
        beneath: tuple[Option[StackLayer[R]], ...] = (NOTHING, *map(Some, self.layers))
        shown = tuple(layer.visible and (layer.solo or not soloed) for layer in self.layers)
        consumed = (*(visible and layer.matte for layer, visible in zip(self.layers[1:], shown[1:])), False)
        return tuple((layer, below) for layer, below, visible, is_matte in zip(self.layers, beneath, shown, consumed) if visible and not is_matte)

    def fresh(self) -> Iterator[Identifier]:
        """Layer keys the stack holds no layer under, in order."""
        taken = frozenset(layer.key for layer in self.layers)
        return (key for index in itertools.count(1) for key in (f"layer_{index}",) if key not in taken)

    def layer(self, index: int) -> Outcome[StackLayer[R]]:
        """Returns the layer at a bottom-first index, absent past the stack."""
        return option.of_optional(self.layers[index] if 0 <= index < len(self.layers) else None).to_result_with(partial(Fault.of, Reason.ABSENT, type(self), member=index))

    def edited(self, edit: Edit, target: StackTarget, seeded: Callable[[CompositorRecord], Outcome[CompositorRecord]]) -> Outcome[tuple["LayerStack", int, Order]]:
        """Applies an edit to a target's item, answering the edited stack, active layer index, and prior value order."""
        absent = partial(Fault.of, Reason.ABSENT, type(self), member=target)
        if (mask := target.mask) is not None:
            return (
                target.blend
                .get(Blend, self)
                .filter(lambda blend: 0 <= mask < blend.masks)
                .to_result_with(absent)
                .bind(lambda blend: self.masked(target, {Edit.REMOVE: -1, Edit.DUPLICATE: 1}.get(edit, 0)).map(lambda stack: (stack, target.layer, edit.reordered(mask, blend.masks))))
            )
        layer_edit = target.entry is None
        lens = Lens((LAYERS,)) if layer_edit else effects_lens(target.layer)
        index = target.layer if target.entry is None else target.entry

        def fresh(item: object) -> Outcome[object]:
            match item:
                case StackLayer():
                    return Ok(msgspec.structs.replace(item, blend=Blend(), matte=False))
                case Entry(record=record):
                    return seeded(record).map(Entry)
                case _:
                    return Ok(item)

        def applied_edit(items: tuple[object, ...]) -> Outcome[tuple[LayerStack, int, Order]]:
            order = edit.reordered(index, len(items), drawn_reversed=layer_edit)

            def selected(position: int, at: int) -> object:
                item = items[at]
                return msgspec.structs.replace(item, key=next(self.fresh())) if isinstance(item, StackLayer) and edit is Edit.DUPLICATE and position == index + 1 else item

            kept = accumulated(prior.map(lambda at: Ok(selected(position, at))).default_with(lambda: fresh(items[index])) for position, prior in enumerate(order))
            moved = max((position for position, prior in enumerate(order) if prior == Some(index)), default=index if edit is Edit.RESET else max(index - 1, 0))
            active = moved if layer_edit else target.layer
            return kept.bind(lambda changed: lens.modify(tuple, self, lambda _: changed).to_result_with(absent).map(lambda stack: (stack, active, order)))

        found = lens.get(tuple, self).filter(lambda items: 0 <= index < len(items))
        return found.to_result_with(absent).bind(applied_edit)

    def masked(self, target: StackTarget, change: int) -> Outcome[Self]:
        """Changes the mask count of the targeted blend by `change`, never below zero."""
        changed = target.blend.modify(Blend, self, lambda blend: msgspec.structs.replace(blend, masks=max(blend.masks + change, 0)))
        return changed.to_result_with(partial(Fault.of, Reason.ABSENT, type(self), member=target))


LAYERS: Final[MemberDescriptorType] = LayerStack.__dict__["_layers"]


@final
class StoredLayer[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True):
    """Structure of one layer the stack group stores under the layer key, its name, flags, and order held by its layer row."""

    source: Source
    _effects: tuple[Entry[R], ...] = msgspec.field(default=(), name="effects")
    blend: Blend = Blend()

    @property
    def effects(self) -> tuple[Entry[R], ...]:
        """Effects stored in stack order."""
        return self._effects


# --- [OPERATIONS] -----------------------------------------------------------------------


def effects_lens(layer: int, /) -> Lens:
    """Lens reaching a layer's effect entries."""
    return Lens((LAYERS, layer, StackLayer.__dict__["_effects"]))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "COMPOSITE_PART",
    "EFFECTS",
    "IMAGE_OUTPUT",
    "OWNERSHIP",
    "PINNED",
    "TITLE",
    "Adjustment",
    "Edit",
    "LayerStack",
    "NodeSource",
    "Order",
    "RenderPass",
    "Source",
    "StackLayer",
    "StackTarget",
    "StoredLayer",
]
