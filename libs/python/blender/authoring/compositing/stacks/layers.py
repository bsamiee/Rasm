"""Layers of a finishing stack as records, and the edits that leave every layer, effect and mask under its key."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from typing import Final, final, Self

import bpy
from expression import Error, Ok
import msgspec

from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.entries import Pinned, StackEnd
from rasm.compositing.keys import keyed
from rasm.compositing.operations.blending import Blend, BlendMask
from rasm.compositing.operations.coordinates import Placement
from rasm.compositing.operations.masks import TrackMatte
from rasm.compositing.stacks.recombination import Recombined
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.nodes.interfaces.controls import item_key
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE_OUTPUT: Final = "Image"
COMPOSITE_PART: Final = "Composite"
OWNERSHIP: Final = Ownership(kind=bpy.types.CompositorNodeTree, key="layer_stack", persistence=Persistence.FAKE_USER, single=False)
TITLE: Final = bpy.path.display_name(OWNERSHIP.key)
PINNED: Final = Pinned(ownership=OWNERSHIP, edge=StackEnd.HEAD)

# --- [TYPES] ----------------------------------------------------------------------------

type Source = Adjustment | RenderPass | NodeSource | Recombined


class Adjustment(Case, frozen=True):
    """The composite beneath, changed by the effects of the layer."""


class RenderPass(Case, frozen=True, kw_only=True):
    """One output of a view layer."""

    layer: str
    output: str = IMAGE_OUTPUT


class NodeSource(Case, frozen=True, kw_only=True):
    """Output of a node in the stack's own tree, whose settings stay on the node."""

    node: str
    output: str


class StackPlace(msgspec.Struct, frozen=True, omit_defaults=True):
    """A layer, an effect in it, or a mask on the blend of either, by their keys."""

    layer: str
    effect: str | None = None
    mask: str | None = None

    @property
    def leaf(self) -> str:
        """Key of the innermost thing the place names."""
        return next(key for key in (self.mask, self.effect, self.layer) if key is not None)

    def __contains__(self, other: Self) -> bool:
        """Whether another place is this one or within it."""
        return self.layer == other.layer and self.effect in {None, other.effect} and self.mask in {None, other.mask}


@final
class StackLayer[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, omit_defaults=True, rename={"_effects": "effects"}):
    """Picture through effects and a placement, mixed over the layers beneath.

    `matte` takes the layer beneath as the coverage of this one, and out of the composite. While one layer is `solo`, only solo layers show.
    `use_effects` turns every effect of the layer off at once.
    """

    name: str
    source: Source = Adjustment()
    _effects: tuple[Entry[R], ...] = msgspec.field(default=(), name="effects")
    use_effects: bool = True
    placement: Placement = Placement()
    blend: Blend = Blend()
    matte: TrackMatte | None = None
    visible: bool = True
    solo: bool = False
    key: str = ""

    @property
    def effects(self) -> tuple[Entry[R], ...]:
        """Effects in the order they run."""
        return self._effects

    @property
    def node(self) -> Identifier:
        """Key of the layer's source node."""
        return item_key(self.key, StackLayer.source)

    @property
    def mask_part(self) -> str:
        """Part of a layered file that holds the coverage of the layer."""
        return f"{self.key} Mask"

    @property
    def composite_part(self) -> str:
        """Part of a layered file that holds the composite up to the layer."""
        return f"{self.key} {COMPOSITE_PART}"

    @property
    def plain(self) -> bool:
        """Whether the layer shows its source as it is, but for its blend mode and opacity."""
        return not self.blend.masks and self.matte is None and not self.effects and self.placement == Placement()


@final
class LayerStack[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, omit_defaults=True, rename={"_layers": "layers"}):
    """Layers from the bottom up over a transparent frame, with every value of each.

    Layers and effects without a key get one that is free in the whole stack. A key stays with its layer, effect or mask through every edit.
    """

    _layers: tuple[StackLayer[R], ...] = msgspec.field(default=(), name="layers")

    def __post_init__(self) -> None:
        """Gives each new layer and effect a key of its own."""
        layers = keyed(self._layers, lambda _: "layer")
        effects = iter(keyed((entry for layer in layers for entry in layer.effects), lambda entry: item_key(type(entry.record)), taken=frozenset(layer.key for layer in layers)))
        filled = tuple(msgspec.structs.replace(layer, _effects=tuple(next(effects) for _ in layer.effects)) if layer.effects else layer for layer in layers)
        msgspec.structs.force_setattr(self, "_layers", filled)

    @property
    def layers(self) -> tuple[StackLayer[R], ...]:
        """Layers from the bottom up."""
        return self._layers

    @property
    def effects(self) -> dict[Identifier, tuple[StackLayer[R], Entry[R]]]:
        """Every effect by key, with the layer it runs in."""
        return {entry.key: (layer, entry) for layer in self.layers for entry in layer.effects}

    def composited(self) -> tuple[StackLayer[R], ...]:
        """Returns the layers the composite takes in: the solo ones where there are any, without those another layer uses as its matte."""
        soloed = any(layer.solo for layer in self.layers)
        mattes = frozenset(below.key for below, layer in zip(self.layers, self.layers[1:]) if layer.matte is not None)
        return tuple(layer for layer in self.layers if (layer.solo or not soloed) and layer.key not in mattes)

    def mixed(self, share: float, /) -> Self:
        """Returns the stack with every effect mixed at a share of its opacity, as a look at half strength."""

        def scaled(entry: Entry[R]) -> Entry[R]:
            blend = Blend() if entry.blend is None else entry.blend
            return msgspec.structs.replace(entry, blend=msgspec.structs.replace(blend, opacity=min(float(blend.opacity) * share, 1.0)))

        return msgspec.structs.replace(self, _layers=tuple(msgspec.structs.replace(layer, _effects=tuple(map(scaled, layer.effects))) for layer in self.layers))

    # --- [PLACES]

    def layer(self, key: str, /) -> Outcome[StackLayer[R]]:
        """Returns the layer of a key."""
        return self._held(StackPlace(key)).bind(lambda _: Ok(next(layer for layer in self.layers if layer.key == key)))

    def _held(self, place: StackPlace, /) -> Outcome[StackPlace]:
        return Ok(place) if place in frozenset(self.places()) else Error(Fault.of(Reason.ABSENT, type(self), member=place))

    def places(self) -> Iterator[StackPlace]:
        """Yields every layer, effect and mask, each before what it holds."""
        for layer in self.layers:
            yield StackPlace(layer.key)
            yield from (StackPlace(layer.key, mask=mask.key) for mask in layer.blend.masks)
            for entry in layer.effects:
                yield StackPlace(layer.key, entry.key)
                yield from (StackPlace(layer.key, entry.key, mask.key) for mask in (() if entry.blend is None else entry.blend.masks))

    # --- [EDITS]

    def changed(self, key: str, edit: Callable[[StackLayer[R]], StackLayer[R]], /) -> Self:
        """Returns the stack with one layer edited."""
        return msgspec.structs.replace(self, _layers=tuple(edit(layer) if layer.key == key else layer for layer in self.layers))

    def _siblings(self, place: StackPlace, edit: "Callable[[tuple[StackLayer[R] | Entry[R] | BlendMask, ...]], Iterable[StackLayer[R] | Entry[R] | BlendMask]]", /) -> Self:
        """Edits the layers, effects or masks a place is one of."""

        def masked(blend: Blend | None) -> Blend:
            return msgspec.structs.replace(blend or Blend(), masks=tuple(edit((blend or Blend()).masks)))

        def within(layer: StackLayer[R]) -> StackLayer[R]:
            match place:
                case StackPlace(effect=None):
                    return msgspec.structs.replace(layer, blend=masked(layer.blend))
                case StackPlace(mask=None):
                    return msgspec.structs.replace(layer, _effects=tuple(edit(layer.effects)))
                case _:
                    effects = tuple(msgspec.structs.replace(entry, blend=masked(entry.blend)) if entry.key == place.effect else entry for entry in layer.effects)
                    return msgspec.structs.replace(layer, _effects=effects)

        return msgspec.structs.replace(self, _layers=tuple(edit(self.layers))) if place.effect is None and place.mask is None else self.changed(place.layer, within)

    def siblings(self, place: StackPlace, /) -> tuple[str, ...]:
        """Returns the keys of the layers, effects or masks a place is one of, in order."""
        held = next((layer for layer in self.layers if layer.key == place.layer), None)
        if place.effect is None and place.mask is None:
            return tuple(layer.key for layer in self.layers)
        effects = () if held is None else held.effects
        if place.mask is None:
            return tuple(entry.key for entry in effects)
        blend = (None if held is None else held.blend) if place.effect is None else next((entry.blend for entry in effects if entry.key == place.effect), None)
        return () if blend is None else tuple(mask.key for mask in blend.masks)

    def replaced(self, place: StackPlace, item: StackLayer[R] | Entry[R] | BlendMask, /) -> Self:
        """Returns the stack with another layer, effect or mask under the key of a place."""
        return self._siblings(place, lambda held: (item if found.key == place.leaf else found for found in held))

    def inserted(self, layers: Iterable[StackLayer[R]], /, *, after: str | None = None) -> Self:
        """Returns the stack with layers above another one, or on top. A key already taken goes, and the layer gets one of its own."""
        fresh = tuple(layer if layer.key and layer.key not in {held.key for held in self.layers} else unkeyed(layer) for layer in layers)
        index = next((index for index, layer in enumerate(self.layers, 1) if layer.key == after), len(self.layers))
        return msgspec.structs.replace(self, _layers=(*self.layers[:index], *fresh, *self.layers[index:]))

    def added(self, place: StackPlace, item: Entry[R] | BlendMask, index: int | None = None, /) -> Outcome[Self]:
        """Returns the stack with an effect in the layer of a place, or a mask on the blend of the place, last or at an index."""
        beside = msgspec.structs.replace(place, mask="") if isinstance(item, BlendMask) else StackPlace(place.layer, "")
        return self._held(place).map(lambda _: self._siblings(beside, lambda held: (*held[: len(held) if index is None else index], item, *(() if index is None else held[index:]))))

    def removed(self, place: StackPlace, /) -> Outcome[Self]:
        """Returns the stack without a layer, an effect or a mask."""
        return self._held(place).map(lambda _: self._siblings(place, lambda held: (item for item in held if item.key != place.leaf)))

    def moved(self, place: StackPlace, index: int, /, *, layer: str | None = None) -> Outcome[Self]:
        """Returns the stack with a layer, an effect or a mask at another index among its own, an effect in another layer when given."""

        def reordered(held: tuple[StackLayer[R] | Entry[R] | BlendMask, ...]) -> Iterable[StackLayer[R] | Entry[R] | BlendMask]:
            others = tuple(item for item in held if item.key != place.leaf)
            return (*others[:index], *(item for item in held if item.key == place.leaf), *others[index:])

        if layer is None or layer == place.layer:
            return self._held(place).map(lambda _: self._siblings(place, reordered))
        if place.effect is None or place.mask is not None:
            return Error(Fault.of(Reason.OUTSIDE, type(self), place, member="an effect"))
        return self._held(place).bind(lambda _: self.removed(place)).bind(lambda rest: rest.added(StackPlace(layer), self.effects[str(place.effect)][1], index))

    def duplicated(self, place: StackPlace, /) -> Outcome[tuple[Self, Mapping[StackPlace, StackPlace]]]:
        """Returns the stack with a copy after a layer, an effect or a mask, and the new place of everything the copy holds."""

        def copied(held: tuple[StackLayer[R] | Entry[R] | BlendMask, ...]) -> Iterable[StackLayer[R] | Entry[R] | BlendMask]:
            return (made for item in held for made in ((item, unkeyed(item)) if item.key == place.leaf else (item,)))

        def paired(stack: Self) -> tuple[Self, Mapping[StackPlace, StackPlace]]:
            known = frozenset(self.places())
            fresh = (found for found in stack.places() if found not in known)
            return stack, dict(zip((found for found in self.places() if found in place), fresh, strict=True))

        return self._held(place).map(lambda _: paired(self._siblings(place, copied)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def unkeyed[T: (StackLayer, Entry, BlendMask)](item: T, /) -> T:
    """Returns a layer with its effects, an effect, or a mask without the keys a stack gave them. Masks inside it keep theirs, as those are free in its own blend."""
    match item:
        case StackLayer():
            return msgspec.structs.replace(item, key="", _effects=tuple(map(unkeyed, item.effects)))
        case _:
            return msgspec.structs.replace(item, key="")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COMPOSITE_PART", "IMAGE_OUTPUT", "OWNERSHIP", "PINNED", "TITLE", "Adjustment", "LayerStack", "NodeSource", "RenderPass", "Source", "StackLayer", "StackPlace"]
