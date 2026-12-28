"""What of a layer stack shapes its group, and what the inputs of that group hold."""

from collections.abc import Mapping

from expression import Ok
import msgspec

from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.operations.blending import Blend, BlendMask
from rasm.compositing.operations.coordinates import Placement
from rasm.compositing.operations.masks import TrackMatte
from rasm.compositing.stacks.layers import LayerStack, Source, StackLayer
from rasm.compositing.stacks.recombination import LightGroup, LightGroups, Lobes, Recombined
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.controls import controls, decode_controls, item_key
from rasm.nodes.settings.contents import EditorSettings
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render.compositor_effects import Enabled

# --- [OPERATIONS] -----------------------------------------------------------------------


def settings(layer: StackLayer, /) -> dict[Identifier, msgspec.Struct]:
    """Returns the records of a layer whose controls its panels show, each by the key that leads them."""
    gains = {StackLayer.source: layer.source.recombination} if isinstance(layer.source, Recombined) else {}
    held = {**gains, StackLayer.placement: layer.placement, StackLayer.blend: layer.blend, **({} if layer.matte is None else {StackLayer.matte: layer.matte})}
    return {item_key(layer.key, name): record for name, record in held.items()}


def effects_key(layer: StackLayer, /) -> Identifier:
    """Returns the key of the checkbox that runs the effects of a layer."""
    return item_key(layer.key, "effects")


def structure(stack: LayerStack, catalog: EffectCatalog, /) -> Outcome[LayerStack]:
    """Returns a stack with every control at its default, which leaves the layers, effects and masks with their keys, names and sources.

    An effect that only shows something in the viewport is refused, as a layer runs in a final render as well.
    """

    def source(held: Source) -> Source:
        match held:
            case Recombined(recombination=LightGroups(groups=groups)):
                return msgspec.structs.replace(held, recombination=LightGroups(groups=tuple(LightGroup(name=group.name, key=group.key) for group in groups)))
            case Recombined():
                return msgspec.structs.replace(held, recombination=Lobes())
            case _:
                return held

    def plain(layer: StackLayer) -> Outcome[StackLayer]:
        def shaped(entry: Entry) -> Outcome[Entry]:
            return (
                catalog
                .find(type(entry.record))
                .filter_with(lambda effect: effect.enables == frozenset(Enabled), lambda effect: Fault.of(Reason.OUTSIDE, layer.name, effect.title, member="effects a final render runs"))
                .map(lambda effect: msgspec.structs.replace(effect.structure(entry), enables=frozenset(Enabled)))
            )

        return accumulated(map(shaped, layer.effects)).map(
            lambda effects: StackLayer(
                key=layer.key,
                name=layer.name,
                source=source(layer.source),
                _effects=effects,
                placement=Placement(),
                blend=Blend(masks=tuple(BlendMask(key=mask.key) for mask in layer.blend.masks)),
                matte=None if layer.matte is None else TrackMatte(),
                solo=layer.solo,
            )
        )

    return accumulated(map(plain, stack.layers)).map(LayerStack)


def values(stack: LayerStack, catalog: EffectCatalog, /) -> Outcome[dict[Identifier, Value | EditorSettings]]:
    """Returns the input values a stack states, by key. An effect whose blend is left open states none for it."""

    def stated(layer: StackLayer) -> Outcome[dict[Identifier, Value | EditorSettings]]:
        def inputs(entry: Entry) -> Outcome[dict[Identifier, Value | EditorSettings]]:
            running = {} if entry.enables is None else {entry.key: bool(entry.enables)}
            return catalog.find(type(entry.record)).map(lambda effect: running | {item_key(entry.key, key): value for key, value in effect.values(entry).items()})

        shown = {key: socket.default_value for name, record in settings(layer).items() for key, part in controls(record, name) for socket in part.socket.to_list() if socket.default_value is not None}
        own = {layer.key: layer.visible, effects_key(layer): layer.use_effects} | shown
        return accumulated(map(inputs, layer.effects)).map(lambda found: own | {key: value for held in found for key, value in held.items()})

    return accumulated(map(stated, stack.layers)).map(lambda found: {key: value for held in found for key, value in held.items()})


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

    return accumulated(map(decoded, stack.layers)).map(LayerStack) if stack.layers else Ok(stack)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
