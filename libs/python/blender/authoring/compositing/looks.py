"""Looks as files: a Common LUT Format table any grading program reads, with the effects it stands for inside."""

import base64
from collections.abc import Callable, Iterator, Mapping
from functools import cached_property, partial
from itertools import starmap
from pathlib import Path
from types import GenericAlias
from typing import ClassVar, Final
import zlib

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.compositing.effects.inputs import captured, rebased, restored
from rasm.compositing.effects.presets import applied, recorded, Valued
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.luts.files import reloaded, STAMPS
from rasm.compositing.operations.blending import BLEND, MODE, OPACITY
from rasm.compositing.panels.fields import holds_file
from rasm.compositing.previews.rendering import TilePlan
from rasm.compositing.registration import EffectChain
from rasm.compositing.stacks.layers import Adjustment, LayerStack, StackLayer
from rasm.compositing.stacks.store import LayerStackService
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color.management import display_view, working_space
from rasm.nodes.interfaces.controls import item_key
from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.rasters.color.processors import called
from rasm.rasters.files.luts import LutOutput
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Name
from rasm.records.files import atomic_write, read_bytes
from rasm.records.hashes import content_hash
from rasm.render.compositor_effects import Enabled

# --- [VALUES] ---------------------------------------------------------------------------

RECIPE: Final = "Recipe"
TABLE: Final = Lattice(size=65, shaper=Logarithmic())

# --- [TYPES] ----------------------------------------------------------------------------


class SavedView(msgspec.Struct, frozen=True, kw_only=True):
    """Display and view a scene shows its light through."""

    display: str
    settings: Snapshot


class SceneLook[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Effects, layer stack and view that give a scene its look, with the files the effects read."""

    working_space: str
    effects: dict[Name, Valued[Entry[R]]]
    stack: Valued[LayerStack[R]] | None = None
    view: SavedView | None = None
    files: dict[str, bytes] = {}

    @property
    def entries(self) -> Iterator[Entry[R]]:
        """Every effect, those of the layer stack first."""
        layers = () if self.stack is None else self.stack.structure.layers
        return (entry for held in (*(layer.effects for layer in layers), tuple(valued.structure for valued in self.effects.values())) for entry in held)


class LookFiles(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Saves the look of a scene to a file and gives a saved one to another scene.

    To other programs the file is a table from scene-linear light to the display. It leaves out
    effects that read neighboring pixels, and names them in its description.
    """

    chain: EffectChain
    suffix: ClassVar[str] = ".clf"

    @cached_property
    def decoder(self) -> msgspec.json.Decoder[SceneLook]:
        """Decoder over the records of the effects the chain offers."""
        return msgspec.json.Decoder(GenericAlias(SceneLook, (self.chain.rows.form,)))

    @property
    def prerequisites(self) -> Declarations:
        """The chain, and the stamps that notice a changed file."""
        return self.chain, STAMPS

    # --- [SCENES]

    def of(self, addon: Addon, scene: bpy.types.Scene, /) -> Outcome[SceneLook]:
        """Reads the look a scene has."""

        def stacked(service: LayerStackService) -> Outcome[Valued[LayerStack] | None]:
            return (
                service
                .head(scene)
                .to_option()
                .map(lambda held: combined(service.read(held[1]), captured(addon, held[0])).map(lambda stack, values: Valued(stack, values=values)))
                .default_value(Ok(None))
            )

        def joined(effects: dict[Name, Valued[Entry]], stack: Valued[LayerStack] | None) -> Outcome[SceneLook]:
            look = SceneLook(working_space=bpy.data.colorspace.working_space_interop_id, effects=effects, stack=stack)
            paths = dict.fromkeys(path for entry in look.entries for path in file_fields(entry.record).values())
            files = accumulated(read_bytes(Path(bpy.path.abspath(path))) for path in paths).map(lambda held: dict(zip(paths, held, strict=True)))
            view = Ok(None) if self.forms(look) else Snapshot.capture(scene.view_settings).map(lambda held: SavedView(display=scene.display_settings.display_device, settings=held))
            return combined(files, view).map(lambda held, shown: msgspec.structs.replace(look, files=held, view=shown))

        return combined(recorded(self.chain.rows, addon, scene), self.chain.stacks.bound(addon).bind(stacked)).bind(joined)

    def forms(self, look: SceneLook, /) -> bool:
        """Whether an effect of the look forms the picture for a display, in place of the scene's own view."""
        return self.chain.closing is not None and any(type(entry.record) is self.chain.closing.record for entry in look.entries)

    def give(self, addon: Addon, context: bpy.types.Context, look: SceneLook, /) -> Outcome[tuple[Fault, ...]]:
        """Gives a scene the look in place of its own, which comes back when a step fails.

        Returns:
            What keeps the look from showing as it was saved.
        """
        rows = self.chain.rows

        def placed(scene: bpy.types.Scene, service: LayerStackService, given: SceneLook) -> Outcome[None]:
            def stacked(_: object) -> Outcome[None]:
                match service.head(scene).is_ok(), given.stack:
                    case False, None:
                        return Ok(None)
                    case _, stack:
                        desired = Valued(LayerStack(())) if stack is None else stack
                        return (
                            service
                            .looked(scene, desired, 100, context)
                            .bind(lambda _: service.head(scene))
                            .bind(lambda held: desired.rebased("").map(partial(restored, addon, held[0])).default_value(Ok(False)))
                            .map(lambda _: None)
                        )

            leaving = tuple(held.entry.name for held in rows.owned(addon, scene) if held.entry.name not in given.effects)
            view = Ok(None) if given.view is None else shown(scene, given.view)
            return view.bind(lambda _: accumulated(rows.removed(addon, scene, name) for name in leaving)).bind(lambda _: applied(rows, addon, scene, given.effects)).bind(stacked)

        def exchanged(scene: bpy.types.Scene, service: LayerStackService) -> Outcome[None]:
            def recovered(prior: SceneLook, faults: tuple[Fault, ...]) -> Outcome[None]:
                addon.log.faults(placed(scene, service, prior))
                return Error(faults)

            return self.of(addon, scene).bind(lambda prior: relinked(addon, look).bind(partial(placed, scene, service)).or_else_with(partial(recovered, prior)))

        held = bpy.data.colorspace.working_space_interop_id
        differs = () if look.working_space == held else Fault.of(Reason.UNMET, "This file", member=f"the working space {look.working_space} its look was made in, so colors differ")
        return combined(context_member(context, bpy.types.Scene), self.chain.stacks.bound(addon)).bind(exchanged).map(lambda _: tuple(differs))

    # --- [FILES]

    def write(self, addon: Addon, scene: bpy.types.Scene, path: Path, /, *, lattice: Lattice = TABLE) -> Outcome[tuple[str, ...]]:
        """Writes the look of a scene to a file.

        Returns:
            Titles of the effects its table leaves out.
        """
        config, space = PyOpenColorIO.GetCurrentConfig(), working_space()
        view = display_view(scene)

        def tabled(look: SceneLook, recipe: bytes) -> Outcome[tuple[str, ...]]:
            entries, stack = self.pointwise(addon, scene, look)
            ran = (*(look.effects[entry.name].structure for entry in entries), *(() if stack is None else (entry for layer in stack.structure.layers for entry in layer.effects)))
            rendered = tuple(entry for entry in look.entries if not any(entry is held.structure and Enabled.RENDER not in held.enables for held in look.effects.values()))
            titles, left = (tuple(dict.fromkeys(self.title(entry) for entry in rendered if any(entry is held for held in ran) is kept)) for kept in (True, False))
            tiles, plan = self.chain.tiles, TilePlan(routed=(), offered=(), stack=stack)
            sampled = partial(tiles.preview.sampled, addon, scene, entries, place=partial(tiles.place_plan, plan, has_input=True))

            def formed(values: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
                return Ok(values) if self.forms(look) else view.form(config, values, space)

            def described(table: PyOpenColorIO.GroupTransform) -> PyOpenColorIO.GroupTransform:
                metadata = table.getFormatMetadata()
                metadata.setName(path.stem)
                metadata.setID(content_hash(SceneLook, recipe).hex())
                for element, text in (
                    ("Description", f"Effects in the table: {', '.join(titles) or 'none'}"),
                    *((("Description", f"Effects left out: {', '.join(left)}"),) if left else ()),
                    ("InputDescriptor", space.name),
                    ("OutputDescriptor", view.display if self.forms(look) else f"{view.display}, {view.view}"),
                    ("Info", ""),
                ):
                    metadata.addChildElement(element, text)
                next(held for held in metadata.getChildElements() if held.getElementName() == "Info").addChildElement(RECIPE, base64.b64encode(zlib.compress(recipe, 9)).decode())
                return table

            return lattice.samples().bind(sampled).bind(formed).map(lattice.transform).map(described).bind(lambda table: LutOutput.clf().written({path: table}, config=config)).map(lambda _: left)

        return self.of(addon, scene).bind(lambda look: catch(msgspec.json.encode, exception=TypeError)(look).map_error(partial(Fault.of, Reason.UNWRITABLE, path)).bind(partial(tabled, look)))

    def read(self, addon: Addon, path: Path, /) -> Outcome[SceneLook | None]:
        """Reads the look a file holds, None for a transform file without one."""
        raw = PyOpenColorIO.Config.CreateRaw()

        def decoded(recipe: str) -> SceneLook:
            return self.decoder.decode(zlib.decompress(base64.b64decode(recipe, validate=True)))

        def held(source: str) -> Outcome[SceneLook | None]:
            return called(lambda: raw.getProcessor(PyOpenColorIO.FileTransform(src=source)).createGroupTransform().getFormatMetadata(), path).bind(
                lambda metadata: (
                    option
                    .of_optional(next((recipe.getElementValue() for info in children(metadata, "Info") for recipe in children(info, RECIPE)), None))
                    .map(lambda recipe: catch(decoded, exception=ValueError)(recipe).map_error(partial(Fault.of, Reason.INVALID, path)))
                    .default_value(Ok(None))
                )
            )

        return reloaded(addon, str(path), raw).bind(held)

    # --- [TABLES]

    def title(self, entry: Entry, /) -> str:
        """Title of the effect of an entry."""
        return self.chain.rows.offering(type(entry.record)).map(lambda row: row.title).default_value(type(entry.record).__name__)

    def pointwise(self, addon: Addon, scene: bpy.types.Scene, look: SceneLook, /) -> tuple[tuple[bpy.types.SceneCompositorEffect, ...], Valued[LayerStack] | None]:
        """Entries of a scene's look, and the part of its layer stack, that change each pixel by its own color alone."""

        def alone(entry: Entry) -> bool:
            return not entry.blend.masks and self.chain.rows.offering(type(entry.record)).map(lambda row: row.pointwise).default_value(value=False)

        single = frozenset(name for name, held in look.effects.items() if alone(held.structure))
        entries = tuple(held.entry for held in self.chain.rows.owned(addon, scene) if held.entry.name in single and held.entry.enable_for_render)
        return entries, None if look.stack is None else narrowed(look.stack, alone)


# --- [OPERATIONS] -----------------------------------------------------------------------


def children(metadata: PyOpenColorIO.FormatMetadata, name: str, /) -> Iterator[PyOpenColorIO.FormatMetadata]:
    """Elements of a name directly inside another."""
    return (held for held in metadata.getChildElements() if held.getElementName() == name)


def file_fields(record: CompositorRecord, /) -> Mapping[str, str]:
    """Files a record names, by field."""
    return {field.name: path for field in msgspec.structs.fields(record) if holds_file(field.type) and (path := getattr(record, field.name))}


def shown(scene: bpy.types.Scene, view: SavedView, /) -> Outcome[None]:
    """Shows a scene through a saved display and view."""
    return assigned(scene, {("display_settings", "display_device"): view.display}).bind(lambda _: view.settings.apply(scene.view_settings).outcome).map(lambda _: None)


def relinked(addon: Addon, look: SceneLook, /) -> Outcome[SceneLook]:
    """Points each effect at its file: where it was if that file is unchanged, else a copy in the add-on's folder."""

    def placed(path: str, held: bytes) -> Outcome[tuple[str, str]]:
        original, name = Path(bpy.path.abspath(path)), Path(path)
        copy = addon.folder / "looks" / f"{name.stem}-{content_hash(SceneLook, held).hex()[:12]}{name.suffix}"
        there = original.is_file() and read_bytes(original).to_option().filter(lambda current: current == held).is_some()
        return Ok((path, path)) if there else (Ok(copy) if copy.is_file() else atomic_write(copy, held)).map(lambda made: (path, str(made)))

    def moved(paths: Mapping[str, str], entry: Entry) -> Entry:
        named = {field: paths.get(path, path) for field, path in file_fields(entry.record).items()}
        return Entry(msgspec.structs.replace(entry.record, **named), blend=entry.blend) if named else entry

    def renamed(paths: Mapping[str, str]) -> SceneLook:
        effects = {name: msgspec.structs.replace(held, _structure=moved(paths, held.structure)) for name, held in look.effects.items()}
        stack = look.stack
        layers = () if stack is None else tuple(msgspec.structs.replace(layer, _effects=tuple(moved(paths, entry) for entry in layer.effects)) for layer in stack.structure.layers)
        return msgspec.structs.replace(look, effects=effects, stack=None if stack is None else msgspec.structs.replace(stack, _structure=LayerStack(layers)))

    return accumulated(starmap(placed, look.files.items())).map(dict[str, str]).map(renamed)


def narrowed(stack: Valued[LayerStack], keeps: Callable[[Entry], bool], /) -> Valued[LayerStack] | None:
    """The adjustment layers of a stack with the effects a condition keeps and their values, None when no effect is left."""

    def held(layer: StackLayer) -> StackLayer:
        return msgspec.structs.replace(layer, _effects=tuple(filter(keeps, layer.effects)))

    layers = tuple(layer for layer, _ in stack.structure.composited() if isinstance(layer.source, Adjustment) and not layer.blend.masks and any(map(keeps, layer.effects)))
    if not layers:
        return None
    routes = (
        route
        for layer in layers
        for route in (
            *((item_key(layer.key, BLEND, socket.key),) * 2 for socket in (MODE, OPACITY)),
            *zip((place for place, entry in zip(layer.places, layer.effects, strict=True) if keeps(entry)), held(layer).places, strict=True),
        )
    )
    return Valued(LayerStack(tuple(map(held, layers))), values=None if stack.values is None else rebased(stack.values, *routes))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LookFiles", "SceneLook"]
