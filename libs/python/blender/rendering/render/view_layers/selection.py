"""View layers of a scene: which of them render, what each collection does in them, what they are named and for, and the color that marks each."""

from collections.abc import Mapping
import colorsys
from contextlib import ExitStack
from enum import auto, Enum, nonmember
from itertools import batched, count, cycle, islice
from types import MappingProxyType
from typing import Annotated, Final

import bpy
import mathutils

from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.animation import animated_paths
from rasm.datablocks.collections import layer_collections
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member, owning_id
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, Outcome, present
from rasm.records.iterables import reachable
from rasm.records.transactions import commit, remove_on_exit
from rasm.render_jobs.outputs import Fields, NumberKey, OutputName, TextKey

# --- [VALUES] ---------------------------------------------------------------------------

SATURATION: Final = 0.7
VALUE: Final = 0.36

RESTRICTIONS: Final[Mapping[str, Descriptor[bpy.types.BoolProperty]]] = MappingProxyType({
    prop.identifier: Descriptor(root=bpy.types.LayerCollection, prop=prop) for prop in bpy.types.LayerCollection.bl_rna.properties if isinstance(prop, bpy.types.BoolProperty) and not prop.is_readonly
})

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

    def colors(self, count: int, /, *, saturation: float = SATURATION, value: float = VALUE) -> tuple[tuple[float, float, float], ...]:
        """Returns scene-linear palette colors in list order, a published palette cycled and the spectrum spacing hues evenly on the color wheel."""
        encoded = (
            (colorsys.hsv_to_rgb(index / count, saturation, value) for index in range(count))
            if self is Palette.SPECTRUM
            else (tuple(channel / 255 for channel in rgb) for rgb in islice(cycle(batched(bytes.fromhex(self.value), 3, strict=True)), count))
        )
        return tuple((red, green, blue) for red, green, blue in (mathutils.Color(rgb).from_srgb_to_scene_linear()[:] for rgb in encoded))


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


class LayerScope(Enum):
    """The active view layer, the layers that render, or every layer in the current scene."""

    ACTIVE = auto()
    USED = auto()
    ALL = auto()

    owner_type = nonmember(bpy.types.ViewLayer)

    def owners(self, context: bpy.types.Context, /) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
        """Returns the selected layers in scene order."""
        if self is LayerScope.ACTIVE:
            return context_member(context, self.owner_type).map(lambda layer: (layer,))
        return context_member(context, bpy.types.Scene).map(lambda scene: rendered_layers(scene) if self is LayerScope.USED else tuple(scene.view_layers))


# --- [OPERATIONS] -----------------------------------------------------------------------


def rendered_layers(scene: bpy.types.Scene) -> tuple[bpy.types.ViewLayer, ...]:
    """Returns the view layers a render of the scene includes, in list order."""
    return tuple(layer for layer in scene.view_layers if layer.use)


def rendered_objects(layer: bpy.types.ViewLayer, /) -> tuple[bpy.types.Object, ...]:
    """Returns the objects a view layer renders at some frame, in the order of its collections, those its instances show left out.

    A collection hidden in renders hides all inside it. One left out of the layer still shows the collections inside it that are not. `ViewLayer.objects` lists the hidden ones too.
    """
    shown = reachable((layer.layer_collection,), lambda held: (child for child in held.children if not child.collection.hide_render))
    objects = dict.fromkeys(item for held in shown if not held.exclude for item in held.collection.objects)
    return tuple(item for item in objects if not item.hide_render or "hide_render" in animated_paths(item, muted=False).default_value(()))


def layer_of(scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.ViewLayer]:
    """Returns the scene's view layer `name`, absent fault naming it."""
    return present(scene.view_layers, name, scene.view_layers.get(name))


def render_alone(layer: bpy.types.ViewLayer, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Turns `use` on for one layer of its scene and off for the others, answering whether any changed. The scope turns them back when it closes."""
    layers = (held for scene in owning_id(layer, bpy.types.Scene).to_list() for held in scene.view_layers)
    with ExitStack() as rollback:
        return commit(accumulated(write(held, {"use": held == layer}, scope=rollback) for held in layers).map(any), rollback, scope)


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
        case Extent.ISOLATE:
            branches = tuple(layer_collections(root))
            lineage = frozenset((collection, *next((ancestors for node, ancestors in branches if node == collection), ())))
            writes = tuple((node, value == (node in lineage or collection in parents)) for node, parents in branches)
        case Extent.CHILDREN:
            writes = tuple((node, value) for node, _ in layer_collections(collection))
        case Extent.ONE:
            writes = ((collection, value),)
    return (
        present(bpy.types.LayerCollection, restriction, RESTRICTIONS.get(restriction))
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
                        present(layer, collection.name, next((child for child in layer.layer_collection.children if child.collection == collection), None))
                        .bind(lambda branch: restrict_collection(layer, branch, others, value=False, extent=Extent.ISOLATE))
                        .map(lambda _: layer)
                    )

                return remove_on_exit(rollback, scene.view_layers.remove, bpy_call(scene, scene.view_layers.new, collection.name)).bind(configured)

            return commit(accumulated(made(collection) for collection in scene.collection.children if collection not in isolated), rollback, scope)

    return present(bpy.types.LayerCollection, others, RESTRICTIONS.get(others)).bind(split)


# --- [COMPOSITION] ----------------------------------------------------------------------

LAYER_TAG: Final = Attachment(key="layer", form=LayerTag, owner=bpy.types.ViewLayer)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Extent", "LayerScope", "rename_layers", "render_alone", "rendered_layers", "rendered_objects", "restrict_collection", "split_layers"]
