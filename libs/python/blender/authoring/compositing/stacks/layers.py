"""Layers of a finishing stack as records, edits that leave every layer, effect and mask under its key, and the inputs their values are held in."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from typing import Final, final, Self

import bpy
from expression import Error, Ok
import msgspec
import numpy

from rasm.compositing.color.working_space import SceneColor
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorRecord, Entry, stated
from rasm.compositing.effects.entries import Pinned
from rasm.compositing.operations.blending import Blend, BlendMask, keyed
from rasm.compositing.operations.coordinates import Placement
from rasm.compositing.operations.masks import TrackMatte
from rasm.compositing.stacks.recombination import LightGroup, LightGroups, Lobes, Recombined
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.values import Value
from rasm.image_data.settings import ImageSettings
from rasm.nodes.interfaces.controls import controls, decode_controls, item_key
from rasm.nodes.settings.contents import EditorSettings
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Identifier, Name
from rasm.records.structs import Case
from rasm.render.compositor_effects import Enabled

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE_OUTPUT: Final = "Image"
COMPOSITE_PART: Final = "Composite"
OWNERSHIP: Final = Ownership(kind=bpy.types.CompositorNodeTree, key="layer_stack", persistence=Persistence.FAKE_USER, single=False)
TITLE: Final = bpy.path.display_name(OWNERSHIP.key)
PINNED: Final = Pinned(ownership=OWNERSHIP)

# --- [TYPES] ----------------------------------------------------------------------------

type Source = Adjustment | RenderPass | NodeSource | NestedStack | Recombined


class Adjustment(Case, frozen=True):
    """The composite beneath, changed by the effects of the layer."""


class RenderPass(Case, frozen=True, kw_only=True):
    """One output of a view layer."""

    layer: str
    output: str = IMAGE_OUTPUT


class PictureFile(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Image, sequence or movie a node shows, and how Blender reads it."""

    path: str
    settings: ImageSettings = ImageSettings()


class NodeSource(Case, frozen=True, kw_only=True, omit_defaults=True):
    """Output of a node by its class, the first one while `output` is `None`.

    `settings` holds members of the node by data path and `colors` those that are scene colors. A setting left out is Blender's own.
    `picture` is the file of the image it shows, which loads in any blend file.
    """

    node: str
    output: str | None = None
    settings: Mapping[str, Value] = {}
    colors: tuple[tuple[str, SceneColor], ...] = ()
    picture: PictureFile | None = None


class NestedStack[R: CompositorRecord = CompositorRecord](Case, frozen=True, kw_only=True):
    """Layers of another stack of the scene, by the name of that stack, with the values they have here.

    An edit of the layers over there shows here. Layers the named stack does not have make a stack of their own.
    """

    name: Name
    stack: "LayerStack[R]"


class StackPlace(msgspec.Struct, frozen=True, omit_defaults=True):
    """A layer, an effect in it, or a mask on the blend of either, by their keys."""

    layer: str
    effect: str | None = None
    mask: str | None = None

    @property
    def leaf(self) -> str:
        """Key of the innermost thing the place names."""
        return next(key for key in (self.mask, self.effect, self.layer) if key is not None)

    @property
    def lead(self) -> Identifier:
        """What the keys of its inputs start with."""
        holder = self.layer if self.effect is None else self.effect
        return holder if self.mask is None else item_key(holder, StackLayer.blend, Blend.masks, self.mask)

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
    source: Adjustment | RenderPass | NodeSource | NestedStack[R] | Recombined = Adjustment()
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

    def walked(self) -> Iterator[StackLayer[R]]:
        """Yields every layer, those of a nested stack ahead of the layer that shows it."""
        for layer in self.layers:
            if isinstance(layer.source, NestedStack):
                yield from layer.source.stack.walked()
            yield layer

    def taking_part(self) -> dict[Identifier, Identifier | None]:
        """Returns the keys of the layers the composite can show, the solo ones where there are any, each with that of the layer that uses it as its matte."""
        soloed = any(layer.solo for layer in self.layers)
        keys = tuple(layer.key for layer in self.layers if layer.solo or not soloed)
        readers = {below.key: layer.key for below, layer in zip(self.layers, self.layers[1:]) if layer.matte is not None and layer.key in keys}
        return {key: readers.get(key) for key in keys}

    def composited(self) -> tuple[StackLayer[R], ...]:
        """Returns the layers the composite shows now: the visible ones that take part, without those a visible one uses as its matte."""
        part, visible = self.taking_part(), frozenset(layer.key for layer in self.layers if layer.visible)
        return tuple(layer for layer in self.layers if layer.key in visible and layer.key in part and part[layer.key] not in visible)

    def mixed(self, share: float, /) -> Self:
        """Returns the stack with every effect mixed at a share of its opacity, as a look at half strength."""

        def scaled(entry: Entry[R]) -> Entry[R]:
            blend = Blend() if entry.blend is None else entry.blend
            return msgspec.structs.replace(entry, blend=msgspec.structs.replace(blend, opacity=min(float(stated(blend.opacity)) * share, 1.0)))

        return msgspec.structs.replace(self, _layers=tuple(msgspec.structs.replace(layer, _effects=tuple(map(scaled, layer.effects))) for layer in self.layers))

    # --- [PLACES]

    def layer(self, key: str, /) -> Outcome[StackLayer[R]]:
        """Returns the layer of a key."""
        return self._held(StackPlace(key)).bind(lambda _: Ok(next(layer for layer in self.layers if layer.key == key)))

    def item(self, place: StackPlace, /) -> Outcome[StackLayer[R] | Entry[R] | BlendMask]:
        """Returns the layer, the effect or the mask at a place."""
        return self._held(place).map(lambda _: next(item for item in self._row(place) if item.key == place.leaf))

    def _row(self, place: StackPlace, /) -> tuple[StackLayer[R], ...] | tuple[Entry[R], ...] | tuple[BlendMask, ...]:
        """The layers, effects or masks a place is one of, none in a layer or effect the stack lacks."""
        if place.effect is None and place.mask is None:
            return self.layers
        effects = next((layer.effects for layer in self.layers if layer.key == place.layer), ())
        if place.mask is None:
            return effects
        blends = (layer.blend for layer in self.layers if layer.key == place.layer) if place.effect is None else (entry.blend for entry in effects if entry.key == place.effect)
        blend = next(blends, None)
        return () if blend is None else blend.masks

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

    def edited(self, edit: Callable[[StackLayer[R]], StackLayer], /) -> Self:
        """Returns the stack with every layer edited, those of nested stacks as well."""

        def within(layer: StackLayer[R]) -> StackLayer:
            source = layer.source
            return edit(msgspec.structs.replace(layer, source=msgspec.structs.replace(source, stack=source.stack.edited(edit))) if isinstance(source, NestedStack) else layer)

        return msgspec.structs.replace(self, _layers=tuple(map(within, self.layers)))

    def changed(self, key: str, edit: Callable[[StackLayer[R]], StackLayer], /) -> Self:
        """Returns the stack with one layer edited."""
        return msgspec.structs.replace(self, _layers=tuple(edit(layer) if layer.key == key else layer for layer in self.layers))

    def _siblings(self, place: StackPlace, edit: "Callable[[tuple[StackLayer[R] | Entry[R] | BlendMask, ...]], Iterable[StackLayer | Entry | BlendMask]]", /) -> Self:
        """Edits the layers, effects or masks a place is one of."""

        def masked(blend: Blend | None) -> Blend:
            return msgspec.structs.replace(blend or Blend(), masks=tuple(edit((blend or Blend()).masks)))

        def within(layer: StackLayer[R]) -> StackLayer:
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
        return tuple(item.key for item in self._row(place))

    def replaced(self, place: StackPlace, item: StackLayer | Entry | BlendMask, /) -> Self:
        """Returns the stack with another layer, effect or mask under the key of a place."""
        return self._siblings(place, lambda held: (item if found.key == place.leaf else found for found in held))

    def added(self, place: StackPlace | None, item: StackLayer | Entry | BlendMask, index: int | None = None, /) -> Outcome[Self]:
        """Returns the stack with a layer above that of a place, an effect in the layer of a place, or a mask on the blend of the place.

        Without a place a layer comes on top, and without an index an effect or a mask comes last. A key the stack has already goes, and the item gets one of its own.
        """
        if place is None:
            if not isinstance(item, StackLayer):
                return Error(Fault.of(Reason.OUTSIDE, type(self), type(item), member="a layer where no place is given"))
            return Ok(msgspec.structs.replace(self, _layers=(*self.layers, self._free(item))))
        above = place.layer
        beside = StackPlace(above) if isinstance(item, StackLayer) else StackPlace(above, "") if isinstance(item, Entry) else msgspec.structs.replace(place, mask="")

        def grown(held: tuple[StackLayer[R] | Entry[R] | BlendMask, ...]) -> Iterable[StackLayer | Entry | BlendMask]:
            after = next((at for at, found in enumerate(held, 1) if found.key == above), len(held)) if isinstance(item, StackLayer) else len(held)
            at = after if index is None else index
            return (*held[:at], self._free(item) if isinstance(item, StackLayer) else item, *held[at:])

        return self._held(place).map(lambda _: self._siblings(beside, grown))

    def _free(self, layer: StackLayer, /) -> StackLayer:
        return duplicated(layer) if any(held.key == layer.key for held in self.layers) else layer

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

    def duplicated(self) -> Self:
        """Returns the stack a copy of its own takes, every key kept and each effect as a copy beside it takes it. A nested stack stays the one it names."""
        layers = (msgspec.structs.replace(layer, _effects=tuple(msgspec.structs.replace(entry, record=entry.record.duplicated()) for entry in layer.effects)) for layer in self.layers)
        return msgspec.structs.replace(self, _layers=tuple(layers))

    def copied(self, place: StackPlace, /, *, source: "LayerStack | None" = None, onto: StackPlace | None = None) -> Outcome[tuple[Self, Mapping[StackPlace, StackPlace]]]:
        """Returns the stack with a copy of a layer, an effect or a mask, of this stack or of `source`, and the new place of everything the copy holds.

        `onto` takes the copy as `added` does. Without it the copy comes right after the original, and a layer of another stack on top.
        """
        origin, beside = self if source is None else source, source is None and onto is None

        def added(item: StackLayer | Entry | BlendMask) -> Outcome[Self]:
            return self.added(place, duplicated(item), self.siblings(place).index(place.leaf) + 1) if beside else self.added(onto, duplicated(item))

        def paired(stack: Self) -> tuple[Self, Mapping[StackPlace, StackPlace]]:
            known = frozenset(self.places())
            fresh = (found for found in stack.places() if found not in known)
            return stack, dict(zip((found for found in origin.places() if found in place), fresh, strict=True))

        return origin.item(place).bind(added).map(paired)


# --- [OPERATIONS] -----------------------------------------------------------------------


def duplicated[T: StackLayer | Entry | BlendMask](item: T, /) -> T:
    """Returns a layer with its effects, an effect, or a mask as a copy beside it takes them, without the keys a stack gave them. Masks inside it keep theirs, as those are free in its own blend."""
    match item:
        case StackLayer():
            return msgspec.structs.replace(item, key="", _effects=tuple(map(duplicated, item.effects)))
        case Entry():
            return msgspec.structs.replace(item, key="", record=item.record.duplicated())
        case _:
            return msgspec.structs.replace(item, key="")


# --- [INPUTS]


def settings(layer: StackLayer, /) -> dict[Identifier, msgspec.Struct]:
    """Returns the records of a layer whose controls its panels show, each by the key that leads them."""
    gains = {StackLayer.source: layer.source.recombination} if isinstance(layer.source, Recombined) else {}
    held = {**gains, StackLayer.placement: layer.placement, StackLayer.blend: layer.blend, **({} if layer.matte is None else {StackLayer.matte: layer.matte})}
    return {item_key(layer.key, name): record for name, record in held.items()}


def effects_key(layer: StackLayer, /) -> Identifier:
    """Returns the key of the checkbox that runs the effects of a layer."""
    return item_key(layer.key, "effects")


def structure(stack: LayerStack, catalog: EffectCatalog, /, *, inner: bool = True) -> Outcome[LayerStack]:
    """Returns a stack with every control at its default, which leaves the layers, effects and masks with their keys, names and sources, and each source node with its settings.

    An effect that only shows something in the viewport is refused, as a layer runs in a final render as well. A stack nested in it keeps its values unless `inner`.
    """

    def source(held: Source) -> Outcome[Source]:
        match held:
            case Recombined(recombination=LightGroups(groups=groups)):
                return Ok(msgspec.structs.replace(held, recombination=LightGroups(groups=tuple(LightGroup(name=group.name, key=group.key) for group in groups))))
            case Recombined():
                return Ok(msgspec.structs.replace(held, recombination=Lobes()))
            case NestedStack(stack=nested) if inner:
                return structure(nested, catalog).map(lambda shape: msgspec.structs.replace(held, stack=shape))
            case _:
                return Ok(held)

    def plain(layer: StackLayer) -> Outcome[StackLayer]:
        def shaped(entry: Entry) -> Outcome[Entry]:
            return (
                catalog
                .find(type(entry.record))
                .filter_with(lambda effect: effect.enables == frozenset(Enabled), lambda effect: Fault.of(Reason.OUTSIDE, layer.name, effect.title, member="effects a final render runs"))
                .map(lambda effect: msgspec.structs.replace(effect.structure(entry), enables=frozenset(Enabled)))
            )

        return combined(source(layer.source), accumulated(map(shaped, layer.effects))).map(
            lambda shown, effects: StackLayer(
                key=layer.key,
                name=layer.name,
                source=shown,
                _effects=effects,
                placement=Placement(),
                blend=Blend(masks=tuple(BlendMask(key=mask.key) for mask in layer.blend.masks)),
                matte=None if layer.matte is None else TrackMatte(),
                solo=layer.solo,
            )
        )

    return accumulated(map(plain, stack.layers)).map(lambda layers: msgspec.structs.replace(stack, _layers=layers))


def values(stack: LayerStack, catalog: EffectCatalog, /) -> Outcome[dict[Identifier, Value | EditorSettings]]:
    """Returns the input values a stack states, by key. An effect whose blend is left open states none for it."""

    def given(layer: StackLayer) -> Outcome[dict[Identifier, Value | EditorSettings]]:
        def inputs(entry: Entry) -> Outcome[dict[Identifier, Value | EditorSettings]]:
            running = {} if entry.enables is None else {entry.key: bool(entry.enables)}
            return catalog.find(type(entry.record)).map(lambda effect: running | {item_key(entry.key, key): value for key, value in effect.values(entry).items()})

        shown = {
            key: socket.default_value
            for name, record in settings(layer).items()
            for key, part in controls(record, name)
            for socket in (part.socket,)
            if socket is not None and socket.default_value is not None
        }
        own = {layer.key: layer.visible, effects_key(layer): layer.use_effects} | shown
        return accumulated(map(inputs, layer.effects)).map(lambda found: own | {key: value for held in found for key, value in held.items()})

    return accumulated(map(given, stack.layers)).map(lambda found: {key: value for held in found for key, value in held.items()})


def filled(stack: LayerStack, held: Mapping[Identifier, Value | EditorSettings], catalog: EffectCatalog, /) -> Outcome[LayerStack]:
    """Returns the stack a structure and the values of its inputs make."""
    plain = {key: value for key, value in held.items() if not isinstance(value, EditorSettings)}

    def flag(key: Identifier) -> Outcome[bool]:
        return converted_value(bool, key, plain.get(key, True))

    def decoded(layer: StackLayer) -> Outcome[StackLayer]:
        def entered(entry: Entry) -> Outcome[Entry]:
            inside = {key.removeprefix(f"{entry.key}_"): value for key, value in held.items() if key.startswith(f"{entry.key}_")}
            return combined(catalog.find(type(entry.record)).bind(lambda effect: effect.filled(entry, inside)), flag(entry.key)).map(
                lambda found, running: msgspec.structs.replace(found, enables=frozenset(Enabled) if running else frozenset())
            )

        def source() -> Outcome[Source]:
            match layer.source:
                case Recombined(recombination=gains) as held:
                    return decode_controls(gains, plain, layer.node).map(lambda read: msgspec.structs.replace(held, recombination=read))
                case held:
                    return Ok(held)

        matte = Ok(None) if layer.matte is None else decode_controls(layer.matte, plain, layer.key, StackLayer.matte)
        return combined(
            source(),
            accumulated(map(entered, layer.effects)),
            decode_controls(layer.placement, plain, layer.key, StackLayer.placement),
            decode_controls(layer.blend, plain, layer.key, StackLayer.blend),
            matte,
            combined(flag(layer.key), flag(effects_key(layer))).outcome,
        ).map(
            lambda read, effects, placement, blend, track, flags: StackLayer(
                key=layer.key, name=layer.name, source=read, _effects=effects, placement=placement, blend=blend, matte=track, visible=flags[0], use_effects=flags[1], solo=layer.solo
            )
        )

    return accumulated(map(decoded, stack.layers)).map(lambda layers: msgspec.structs.replace(stack, _layers=layers)) if stack.layers else Ok(stack)


def stored(content: LayerStack | StackLayer | Entry, /, *, keyed: bool = False) -> object:
    """Returns the values of a stack, a layer or an effect as Blender stores them, so that two which show the same compare equal.

    Numbers are in single precision and what an entry leaves open is filled in. A nested stack goes without its name, as that is another one where a scene has its name already. The keys a stack gives count where `keyed`.
    """

    def entered(entry: Entry) -> Entry:
        return msgspec.structs.replace(entry, blend=entry.blend or Blend(), enables=frozenset(Enabled) if entry.enables is None else entry.enables)

    def layered(layer: StackLayer) -> StackLayer:
        source = msgspec.structs.replace(layer.source, name="") if isinstance(layer.source, NestedStack) else layer.source
        return msgspec.structs.replace(layer, source=source, _effects=tuple(map(entered, layer.effects)))

    def plain(value: object) -> object:
        match value:
            case float():
                return float(numpy.float32(value))
            case dict():
                return {name: plain(held) for name, held in value.items() if keyed or name != "key"}
            case list() | tuple():
                return tuple(map(plain, value))
            case _:
                return value

    whole = content if isinstance(content, LayerStack) else LayerStack((content if isinstance(content, StackLayer) else StackLayer("", _effects=(content,)),))
    return plain(msgspec.to_builtins(whole.edited(layered), order="deterministic"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Adjustment", "LayerStack", "NestedStack", "NodeSource", "PictureFile", "RenderPass", "StackLayer", "StackPlace"]
