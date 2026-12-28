"""View layers of a scene: which of them render, what each collection does in them, what they are named and for, and the color that marks each."""

from collections.abc import Callable, Mapping
import colorsys
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial
from itertools import batched, count, cycle, islice
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import Ok, option
from expression.extra.result import catch
import mathutils
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.presets import PresetList
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.presets import Preset
from rasm.datablocks.objects.collections import layer_collections
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member, owning_id
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import commit, remove_on_exit
from rasm.render_jobs.outputs import Fields, NumberKey, OutputName, TextKey

# --- [TYPES] ----------------------------------------------------------------------------


class Role(Enum):
    """View layer purpose."""

    BEAUTY = auto()
    DATA = auto()


class Palette(Enum):
    """Evenly spaced hues or published color palettes in sRGB."""

    SPECTRUM = ""
    DESIGN_LIBRARY = "648FFF 785EF0 DC267F FE6100 FFB000"
    WONG = "000000 E69F00 56B4E9 009E73 F0E442 0072B2 D55E00 CC79A7"
    TOL = "332288 117733 44AA99 88CCEE DDCC77 CC6677 AA4499 882255"


VALUE: Final = 0.36


class Extent(Enum):
    """Collections of a view layer a restriction reaches."""

    ONE = auto()
    CHILDREN = auto()
    ISOLATE = auto()


class LayerTag(bpy.types.PropertyGroup):
    """Purpose and tag of a view layer."""

    role: Annotated[str, bpy.props.EnumProperty(name="Role", description="Beauty layers form image, data layers hold data passes and mattes", items=enum_items(Role))]
    color: Annotated[
        mathutils.Color,
        bpy.props.FloatVectorProperty(
            name="Tag", description="Layer color in lists and on its nodes", subtype="COLOR", min=0.0, max=1.0, default=mathutils.Color((VALUE,) * 3).from_srgb_to_scene_linear()[:]
        ),
    ]


# --- [VALUES] ---------------------------------------------------------------------------

SATURATION: Final = 0.7
RESTRICTIONS: Final[Mapping[str, Descriptor[bpy.types.BoolProperty]]] = MappingProxyType({
    prop.identifier: Descriptor(root=bpy.types.LayerCollection, prop=prop) for prop in bpy.types.LayerCollection.bl_rna.properties if isinstance(prop, bpy.types.BoolProperty) and not prop.is_readonly
})

# --- [OPERATIONS] -----------------------------------------------------------------------


def rendered_layers(scene: bpy.types.Scene) -> tuple[bpy.types.ViewLayer, ...]:
    """Returns the view layers a render of the scene includes, in list order."""
    return tuple(layer for layer in scene.view_layers if layer.use)


def layer_of(scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.ViewLayer]:
    """Returns the scene's view layer `name`, absent fault naming it."""
    return catch(lambda: scene.view_layers[name], exception=KeyError)().map_error(lambda cause: Fault.of(Reason.ABSENT, scene.view_layers, cause, member=name))


def render_alone(layer: bpy.types.ViewLayer, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Turns `use` on for one layer of its scene and off for the others, answering whether any changed. The scope turns them back when it closes."""
    layers = (held for scene in owning_id(layer, bpy.types.Scene).to_list() for held in scene.view_layers)
    return accumulated(write(held, {"use": held == layer}, scope=scope) for held in layers).map(any)


def rename_layers(scene: bpy.types.Scene, template: str, /, *, scope: ExitStack | None = None) -> Outcome[int]:
    """Names the layers of a scene from a template.

    `{order:2}` is the place in the list in two digits. `{layer}` is the name a layer has now, without what the template gave it before, so a second run after a move only renumbers.
    A fault keeps every name, and the scope restores them when it closes.

    Returns:
        How many names changed.
    """

    def composed(grammar: OutputName) -> Outcome[tuple[tuple[bpy.types.ViewLayer, str], ...]]:
        def base(layer: bpy.types.ViewLayer) -> str:
            return grammar.parse(layer.name).to_option().map(lambda fields: fields.texts.get(TextKey.LAYER, layer.name)).default_value(layer.name)

        return accumulated(
            grammar.compose(Fields(texts={TextKey.LAYER: base(layer)}, numbers={NumberKey.ORDER: index})).map(lambda name: (layer, name)) for index, layer in enumerate(scene.view_layers, 1)
        )

    def renamed(names: tuple[tuple[bpy.types.ViewLayer, str], ...]) -> Outcome[int]:
        changes = tuple((layer, name) for layer, name in names if name != layer.name)
        taken = {name for layer, target in names for name in (layer.name, target)}
        spare = (name for number in count() if (name := f"_{number}_") not in taken)
        with ExitStack() as rollback:
            swapped = (*zip((layer for layer, _ in changes), spare), *changes)
            return commit(accumulated(write(layer, {"name": name}, scope=rollback) for layer, name in swapped).map(lambda _: len(changes)), rollback, scope)

    return OutputName.of(template).bind(composed).bind(renamed)


# --- [COLLECTIONS]


def restrict_collection(layer: bpy.types.ViewLayer, collection: bpy.types.LayerCollection, restriction: str, /, *, value: bool = True, extent: Extent = Extent.ONE) -> Outcome[int]:
    """Sets what a collection does in a view layer.

    `restriction` is a flag of `LayerCollection`, such as `exclude`, `holdout` or `indirect_only`. `Extent.CHILDREN` also sets the collections inside.
    `Extent.ISOLATE` sets the branch the collection is in, and gives every other collection of the layer the opposite value.

    Returns:
        How many collections changed.
    """
    root = layer.layer_collection
    writes: tuple[tuple[bpy.types.LayerCollection, bool], ...]
    match extent:
        case Extent.ONE:
            writes = ((collection, value),)
        case Extent.CHILDREN:
            writes = tuple((node, value) for node, _ in layer_collections(collection))
        case Extent.ISOLATE:
            branches = tuple(layer_collections(root))
            ancestors = next((ancestors for node, ancestors in branches if node == collection), ())
            lineage = frozenset((*ancestors, collection))
            writes = tuple((node, value == (node in lineage or collection in parents)) for node, parents in branches)
    return (
        option
        .of_optional(RESTRICTIONS.get(restriction))
        .to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.LayerCollection, member=restriction))
        .bind(lambda flag: accumulated(flag.write(node, state) for node, state in writes if node != root))
        .map(lambda priors: sum(prior.is_some() for prior in priors))
    )


def split_layers(scene: bpy.types.Scene, others: str = "indirect_only", /, *, scope: ExitStack | None = None) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
    """Adds a view layer for each top-level collection that no layer isolates yet.

    In its own layer a collection renders alone, and `others` is the restriction the rest take there. A fault removes every added layer again, as does the scope when it closes.

    Returns:
        The added layers, none when each collection has a layer of its own.
    """

    def split(flag: Descriptor[bpy.types.BoolProperty]) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
        shown = (tuple(child.collection for child in layer.layer_collection.children if flag.read(child) is False) for layer in scene.view_layers)
        isolated = frozenset(held[0] for held in shown if len(held) == 1)
        with ExitStack() as rollback:

            def made(collection: bpy.types.Collection) -> Outcome[bpy.types.ViewLayer]:
                def configured(layer: bpy.types.ViewLayer) -> Outcome[bpy.types.ViewLayer]:
                    return (
                        option
                        .of_optional(next((child for child in layer.layer_collection.children if child.collection == collection), None))
                        .to_result_with(lambda: Fault.of(Reason.ABSENT, layer, member=collection.name))
                        .bind(lambda branch: restrict_collection(layer, branch, others, value=False, extent=Extent.ISOLATE))
                        .map(lambda _: layer)
                    )

                return remove_on_exit(rollback, scene.view_layers.remove, Ok(scene.view_layers.new(collection.name))).bind(configured)

            return commit(accumulated(made(collection) for collection in scene.collection.children if collection not in isolated), rollback, scope)

    return option.of_optional(RESTRICTIONS.get(others)).to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.LayerCollection, member=others)).bind(split)


# --- [SETTINGS]


def spread[T](
    value: T,
    layers: tuple[bpy.types.ViewLayer, ...],
    captured: Callable[[bpy.types.ViewLayer], Outcome[T]],
    same: Callable[[T, T], bool],
    applied: Callable[[T, bpy.types.ViewLayer], Outcome[object]],
    reason: str,
) -> Outcome[OperatorResult]:
    """Applies value to each layer whose capture differs, cancelled for `reason` when every layer holds it."""

    def wrote(current: tuple[T, ...]) -> Outcome[OperatorResult]:
        differing = tuple(layer for layer, held in zip(layers, current) if not same(held, value))
        return Finished.of(tuple(applied(value, layer) for layer in differing), unchanged=reason)

    return accumulated(map(captured, layers)).bind(wrote)


def layer_listing[T: msgspec.Struct](
    preset: Preset[T], captured: Callable[[bpy.types.ViewLayer], Outcome[T]], same: Callable[[T, T], bool], applied: Callable[[Addon, T, bpy.types.ViewLayer], Outcome[object]]
) -> PresetList[T]:
    """Preset listing over the context layer's capture, a preset applied to every used layer of the context scene whose capture differs."""

    def current(_addon: Addon, context: bpy.types.Context) -> Outcome[T]:
        return context_member(context, bpy.types.ViewLayer).bind(captured)

    return PresetList(
        preset=preset,
        current=current,
        apply=lambda addon, context, value: context_member(context, bpy.types.Scene).bind(
            lambda scene: spread(value, rendered_layers(scene), captured, same, partial(applied, addon), f"Used view layers of {scene.name} match preset")
        ),
        matches=lambda addon, context, values: current(addon, context).map(lambda held: tuple(same(held, value) for value in values)),
    )


def colors(count: int, palette: Palette = Palette.SPECTRUM, *, saturation: float = SATURATION, value: float = VALUE) -> tuple[tuple[float, float, float], ...]:
    """Returns scene-linear palette colors in list order, a published palette cycled and the spectrum spacing hues evenly on the color wheel."""
    encoded = (
        (colorsys.hsv_to_rgb(index / count, saturation, value) for index in range(count))
        if palette is Palette.SPECTRUM
        else (tuple(channel / 255 for channel in rgb) for rgb in islice(cycle(batched(bytes.fromhex(palette.value), 3, strict=True)), count))
    )
    return tuple((red, green, blue) for red, green, blue in (mathutils.Color(rgb).from_srgb_to_scene_linear()[:] for rgb in encoded))


# --- [COMPOSITION] ----------------------------------------------------------------------

LAYER_TAG: Final = Attachment(key="layer", form=LayerTag, owner=bpy.types.ViewLayer)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Extent", "rename_layers", "render_alone", "rendered_layers", "restrict_collection", "split_layers"]
