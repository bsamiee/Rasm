"""Looks as files: a Common LUT Format table any grading program reads, with the effects it stands for inside."""

import base64
from collections.abc import Callable, Iterator, Mapping
from functools import cached_property, partial
from itertools import starmap
from pathlib import Path
from types import GenericAlias
from typing import ClassVar, Final, Self, TYPE_CHECKING
import zlib

from bl_ui.space_topbar import TOPBAR_MT_file_export, TOPBAR_MT_file_import
import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append
from rasm.addons.operators.files import FileHandler, OpenFiles, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.compositing.color.luts import reloaded
from rasm.compositing.color.working_space import converted
from rasm.compositing.effects.color.colorspace import LUT
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.panels.fields import holds_file
from rasm.compositing.previews.rendering import TilePlan
from rasm.compositing.registration import EffectChain
from rasm.compositing.stacks.layers import Adjustment, LayerStack
from rasm.compositing.stacks.store import PlacedStack, SceneStacks
from rasm.datablocks.rna.conditions import JobRunning
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view, working_space
from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.rasters.color.processors import called
from rasm.rasters.files.luts import LutOutput
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Name
from rasm.records.files import atomic_write, read_bytes
from rasm.records.hashes import content_hash
from rasm.render.compositor_effects import Enabled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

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
    effects: dict[Name, Entry[R]]
    stack: LayerStack[R] | None = None
    view: SavedView | None = None
    files: dict[str, bytes] = {}

    @property
    def entries(self) -> tuple[Entry[R], ...]:
        """Every effect, those of the layer stack first."""
        layers = () if self.stack is None else self.stack.layers
        return (*(entry for layer in layers for entry in layer.effects), *self.effects.values())

    def converted(self) -> Outcome[Self]:
        """Returns the look with its colors in the working space of the open file."""
        target, config = bpy.data.colorspace.working_space_interop_id, PyOpenColorIO.GetCurrentConfig()
        return converted((tuple(self.effects.values()), () if self.stack is None else (self.stack,)), self.working_space, target, config).map(
            lambda held: msgspec.structs.replace(self, working_space=target, effects=dict(zip(self.effects, held[0], strict=True)), stack=next(iter(held[1]), None))
        )


class LookFiles(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Saves the look of a scene to a file and gives a saved one to another scene.

    To other programs the file is a table from scene-linear light to the display. It leaves out
    effects that read neighboring pixels, and names them in its description.
    Declaring it puts both commands in the File menus and takes a file dropped on an editor.
    """

    chain: EffectChain
    suffix: ClassVar[str] = ".clf"

    # --- [COMMANDS]

    @cached_property
    def saving(self) -> Operator:
        """Command writing the look of the scene."""

        def save_look(call: Call) -> Outcome[OperatorResult]:
            """Save the look of this scene to a file that opens here with every effect, and in other programs as a color table."""

            def told(left: tuple[str, ...]) -> Finished:
                without = (("INFO", f"Other programs show it without {', '.join(left)}"),) if left else ()
                return Finished(reports=(*Finished.wrote(call.paths).reports, *without))

            return context_member(call.context, bpy.types.Scene).bind(lambda scene: self.write(call.addon, scene, call.paths[0])).map(told)

        return Operator.of(condition=~JobRunning(kind="RENDER"), invoke=SaveFile(extensions=lambda _: (self.suffix,)), options=frozenset(), icon="EXPORT")(save_look)

    @cached_property
    def opening(self) -> Operator:
        """Command giving the scene a saved look."""

        def open_look(call: Call) -> Outcome[OperatorResult]:
            """Give this scene a saved look in place of its own. A file without one is added as a LUT."""
            path = call.paths[0]

            def given(look: SceneLook | None, scene: bpy.types.Scene) -> Outcome[OperatorResult]:
                if look is not None:
                    return self.give(call.addon, scene, look).map(lambda _: Finished(reports=(("INFO", f"Look {path.stem}"),)))
                placed = self.chain.commands.on(call.addon, scene).place(Entry(LUT(file=str(path))))
                return placed.map(lambda held: Finished(reports=(("INFO", f"Added {held.owner.name}, as {path.name} holds a table alone"),)))

            return combined(self.read(path), context_member(call.context, bpy.types.Scene)).bind(given)

        return Operator.of(condition=~JobRunning(kind="RENDER"), invoke=OpenFiles(extensions=lambda _: (self.suffix,)), icon="IMPORT")(open_look)

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Returns the menu entries of both commands and the handler of dropped files, which takes the suffix from the LUT effect."""
        spaces: frozenset[rna_enums.SpaceTypeItems] = frozenset({"IMAGE_EDITOR", "NODE_EDITOR", "VIEW_3D"})
        return (
            FileHandler(key="look", extensions=(self.suffix,), importing=self.opening, drop=spaces, exclusive=True),
            Append(target=TOPBAR_MT_file_import, items=(Button(self.opening, text=f"Look ({self.suffix})"),)),
            Append(target=TOPBAR_MT_file_export, items=(Button(self.saving, text=f"Look ({self.suffix})"),)),
        )

    # --- [RECIPES]

    @cached_property
    def decoder(self) -> msgspec.json.Decoder[SceneLook]:
        """Decoder over the records of the effects the chain offers."""
        return msgspec.json.Decoder(GenericAlias(SceneLook, (self.chain.catalog.form,)))

    @property
    def prerequisites(self) -> Declarations:
        """The chain, whose effects a look holds."""
        return (self.chain,)

    # --- [SCENES]

    def of(self, addon: Addon, scene: bpy.types.Scene, /) -> Outcome[SceneLook]:
        """Reads the look a scene has."""
        effects = self.chain.commands.on(addon, scene)

        def joined(held: dict[Name, Entry], stack: LayerStack | None) -> Outcome[SceneLook]:
            look = SceneLook(working_space=bpy.data.colorspace.working_space_interop_id, effects=held, stack=stack)
            paths = dict.fromkeys(path for entry in look.entries for path in file_fields(entry.record).values())
            files = accumulated(read_bytes(Path(bpy.path.abspath(path))) for path in paths).map(lambda found: dict(zip(paths, found, strict=True)))
            view = Ok(None) if self.forms(look) else Snapshot.capture(scene.view_settings).map(lambda found: SavedView(display=scene.display_settings.display_device, settings=found))
            return combined(files, view).map(lambda found, shown: msgspec.structs.replace(look, files=found, view=shown))

        return combined(effects.read(), SceneStacks(effects).find().map(PlacedStack.read).default_value(Ok(None))).bind(joined)

    def forms(self, look: SceneLook, /) -> bool:
        """Whether an effect of the look forms the picture for a display, in place of the scene's own view."""
        return self.chain.closing is not None and any(type(entry.record) is self.chain.closing.record for entry in look.entries)

    def give(self, addon: Addon, scene: bpy.types.Scene, look: SceneLook, /) -> Outcome[None]:
        """Gives a scene the look in place of its own, which comes back when a step fails."""
        effects = self.chain.commands.on(addon, scene)
        stacks = SceneStacks(effects)

        def placed(given: SceneLook) -> Outcome[None]:
            leaving = tuple(held.owner.name for held in effects.entries() if held.owner.name not in given.effects)
            stack = LayerStack() if given.stack is None else given.stack
            return (
                (Ok(None) if given.view is None else shown(scene, given.view))
                .bind(lambda _: accumulated(map(effects.remove, leaving)))
                .bind(lambda _: effects.write(given.effects))
                .bind(lambda _: stacks.write(stack) if stacks.entries() or stack.layers else Ok(False))
                .map(lambda _: None)
            )

        def recovered(prior: SceneLook, faults: tuple[Fault, ...]) -> Outcome[None]:
            addon.log.faults(placed(prior))
            return Error(faults)

        given = look.converted().bind(partial(relinked, addon))
        return combined(self.of(addon, scene), given).bind(lambda prior, wanted: placed(wanted).or_else_with(partial(recovered, prior)))

    # --- [FILES]

    def write(self, addon: Addon, scene: bpy.types.Scene, path: Path, /, *, lattice: Lattice = TABLE) -> Outcome[tuple[str, ...]]:
        """Writes the look of a scene to a file.

        Returns:
            Titles of the effects its table leaves out.
        """
        config, space = PyOpenColorIO.GetCurrentConfig(), working_space()
        view = display_view(scene)

        def tabled(look: SceneLook, recipe: bytes) -> Outcome[tuple[str, ...]]:
            single = {name: entry for name, entry in look.effects.items() if self.pointwise(entry) and Enabled.RENDER in (entry.enables or ())}
            owners, stack = tuple(scene.compositor_effects[name] for name in single), None if look.stack is None else narrowed(look.stack, self.pointwise)
            ran = (*single.values(), *(() if stack is None else (entry for layer in stack.layers for entry in layer.effects)))
            rendered = tuple(entry for entry in look.entries if entry.enables is None or Enabled.RENDER in entry.enables)
            titles, left = (tuple(dict.fromkeys(self.title(entry) for entry in rendered if (entry in ran) is kept)) for kept in (True, False))
            tiles, plan = self.chain.tiles, TilePlan(routed=(), offered=(), stack=stack)
            sampled = partial(tiles.preview.sampled, addon, scene, owners, place=partial(tiles.place_plan, plan, has_input=True))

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

    def read(self, path: Path, /) -> Outcome[SceneLook | None]:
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

        return reloaded(str(path), raw).bind(held)

    # --- [TABLES]

    def title(self, entry: Entry, /) -> str:
        """Title of the effect of an entry."""
        return self.chain.catalog.find(type(entry.record)).map(lambda effect: effect.title).default_value(type(entry.record).__name__)

    def pointwise(self, entry: Entry, /) -> bool:
        """Whether an effect changes each pixel by its own color alone."""
        plain = entry.blend is None or not entry.blend.masks
        return plain and self.chain.catalog.find(type(entry.record)).map(lambda effect: effect.pointwise).default_value(value=False)


# --- [OPERATIONS] -----------------------------------------------------------------------


def children(metadata: PyOpenColorIO.FormatMetadata, name: str, /) -> Iterator[PyOpenColorIO.FormatMetadata]:
    """Elements of a name directly inside another."""
    return (held for held in metadata.getChildElements() if held.getElementName() == name)


def file_fields(record: CompositorRecord, /) -> Mapping[str, str]:
    """Files a record names, by field."""
    return {field.name: path for field in msgspec.structs.fields(record) if holds_file(field.type) and (path := getattr(record, field.name))}


def shown(scene: bpy.types.Scene, view: SavedView, /) -> Outcome[None]:
    """Shows a scene through a saved display and view."""
    return write(scene, {"display_settings.display_device": view.display}).bind(lambda _: view.settings.apply(scene.view_settings).outcome).map(lambda _: None)


def relinked(addon: Addon, look: SceneLook, /) -> Outcome[SceneLook]:
    """Points each effect at its file: where it was if that file is unchanged, else a copy in the add-on's folder."""

    def placed(path: str, held: bytes) -> Outcome[tuple[str, str]]:
        original, name = Path(bpy.path.abspath(path)), Path(path)
        copy = addon.folder / "looks" / f"{name.stem}-{content_hash(SceneLook, held).hex()[:12]}{name.suffix}"
        there = original.is_file() and read_bytes(original).to_option().filter(lambda current: current == held).is_some()
        return Ok((path, path)) if there else (Ok(copy) if copy.is_file() else atomic_write(copy, held)).map(lambda made: (path, str(made)))

    def moved(paths: Mapping[str, str], entry: Entry) -> Entry:
        named = {field: paths.get(path, path) for field, path in file_fields(entry.record).items()}
        return msgspec.structs.replace(entry, _record=msgspec.structs.replace(entry.record, **named)) if named else entry

    def renamed(paths: Mapping[str, str]) -> SceneLook:
        layers = () if look.stack is None else tuple(msgspec.structs.replace(layer, _effects=tuple(moved(paths, entry) for entry in layer.effects)) for layer in look.stack.layers)
        return msgspec.structs.replace(look, effects={name: moved(paths, held) for name, held in look.effects.items()}, stack=None if look.stack is None else LayerStack(layers))

    return accumulated(starmap(placed, look.files.items())).map(dict[str, str]).map(renamed)


def narrowed(stack: LayerStack, keeps: Callable[[Entry], bool], /) -> LayerStack | None:
    """The adjustment layers a stack shows with the effects a condition keeps, None when no effect is left."""
    layers = tuple(
        msgspec.structs.replace(layer, _effects=tuple(filter(keeps, layer.effects)))
        for layer in stack.composited()
        if isinstance(layer.source, Adjustment) and layer.visible and not layer.blend.masks and any(map(keeps, layer.effects))
    )
    return LayerStack(layers) if layers else None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LookFiles", "SceneLook"]
