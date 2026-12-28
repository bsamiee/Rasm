"""Looks as files: a Common LUT Format table any grading program reads, with the effects it stands for inside."""

import base64
from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import cached_property, partial
from itertools import starmap
from pathlib import Path
from types import GenericAlias
from typing import ClassVar, Final, TYPE_CHECKING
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
from rasm.compositing.color.transform_nodes import reloaded
from rasm.compositing.effects.color.colorspace import LUT
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.panels.fields import holds_file
from rasm.compositing.previews import TilePlan
from rasm.compositing.registration import EffectChain
from rasm.compositing.stacks.layers import Adjustment, LayerStack, NodeSource, PictureFile, StackLayer
from rasm.compositing.stacks.looks import Look, SceneLook
from rasm.datablocks.rna.conditions import JobRunning
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view, working_space
from rasm.image_data.images import IMAGE_EXTENSIONS
from rasm.image_data.settings import ImageSettings
from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.rasters.color.processors import called
from rasm.rasters.files.luts import LutFormat, LutOutput
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, read_bytes
from rasm.records.hashes import content_hash
from rasm.records.transactions import commit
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


class LookFile[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """The look of a scene with the view it is shown through, where none of its effects forms the picture, and the files its effects read."""

    look: Look[SceneLook[R]]
    view: SavedView | None = None
    files: Mapping[str, bytes] = {}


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

        return Operator.of(condition=~JobRunning(kind="RENDER"), invoke=SaveFile(extensions=(self.suffix,)), options=frozenset(), icon="EXPORT")(save_look)

    @cached_property
    def opening(self) -> Operator:
        """Command giving the scene a saved look."""

        def open_look(call: Call) -> Outcome[OperatorResult]:
            """Give this scene a saved look in place of its own. A file without one is added as a LUT."""
            path = call.paths[0]

            def given(held: LookFile | None, scene: bpy.types.Scene) -> Outcome[OperatorResult]:
                if held is not None:
                    return self.give(call.addon, scene, held).map(lambda _: Finished(reports=(("INFO", f"Look {path.stem}"),)))
                placed = self.chain.commands.on(call.addon, scene).place(Entry(LUT(file=str(path))))
                return placed.map(lambda held: Finished(reports=(("INFO", f"Added {held.owner.name}, as {path.name} holds a table alone"),)))

            return combined(self.read(path), context_member(call.context, bpy.types.Scene)).bind(given)

        return Operator.of(condition=~JobRunning(kind="RENDER"), invoke=OpenFiles(extensions=(self.suffix,)), icon="IMPORT")(open_look)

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
    def decoder(self) -> msgspec.json.Decoder[LookFile]:
        """Decoder over the records of the effects the chain offers."""
        return msgspec.json.Decoder(GenericAlias(LookFile, (self.chain.catalog.form,)))

    @property
    def prerequisites(self) -> Declarations:
        """The chain, whose effects a look holds."""
        return (self.chain,)

    # --- [SCENES]

    def of(self, addon: Addon, scene: bpy.types.Scene, /) -> Outcome[LookFile]:
        """Reads the look a scene has, with the files and the view it needs."""

        def joined(look: SceneLook) -> Outcome[LookFile]:
            layers = () if look.stack is None else look.stack.walked()
            paths = dict.fromkeys((*(path for entry in look.entries for path in file_fields(entry.record).values()), *(path for layer in layers for path in picture_file(layer))))
            files = accumulated(read_bytes(Path(bpy.path.abspath(path))) for path in paths).map(lambda found: dict(zip(paths, found, strict=True)))
            view = Ok(None) if self.forms(look) else Snapshot.capture(scene.view_settings).map(lambda found: SavedView(display=scene.display_settings.display_device, settings=found))
            return combined(files, view).map(lambda found, shown: LookFile(look=Look.of(look), files=found, view=shown))

        return SceneLook.read(self.chain.commands.on(addon, scene)).bind(joined)

    def forms(self, look: SceneLook, /) -> bool:
        """Whether an effect of the look forms the picture for a display, in place of the scene's own view."""
        return self.chain.catalog.forms(look.entries)

    def give(self, addon: Addon, scene: bpy.types.Scene, file: LookFile, /) -> Outcome[None]:
        """Gives a scene the look of a file in place of its own, or leaves it as it was when a step fails."""
        effects, closing = self.chain.commands.on(addon, scene), self.chain.closing

        def viewed(scope: ExitStack) -> Outcome[object]:
            return Ok(None) if file.view is None else shown(scene, file.view, scope)

        def finished(rollback: ExitStack) -> Outcome[object]:
            """Shows the view again where no effect forms the picture, as the one the scene had before gives the scene its own view back when it goes."""
            return Ok(None) if closing is not None and effects.entries(closing) else viewed(rollback)

        def placed(look: SceneLook) -> Outcome[object]:
            with ExitStack() as rollback:
                return commit(viewed(rollback).bind(lambda _: look.write(effects, scope=rollback)).bind(lambda _: finished(rollback)), rollback)

        return file.look.converted().bind(partial(relinked, addon, file.files)).bind(placed).map(lambda _: None)

    # --- [FILES]

    def write(self, addon: Addon, scene: bpy.types.Scene, path: Path, /, *, lattice: Lattice = TABLE) -> Outcome[tuple[str, ...]]:
        """Writes the look of a scene to a file.

        Returns:
            Titles of the effects its table leaves out.
        """
        config, space = PyOpenColorIO.GetCurrentConfig(), working_space()
        view = display_view(scene)

        def tabled(file: LookFile, recipe: bytes) -> Outcome[tuple[str, ...]]:
            look = file.look.content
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
                metadata.setID(content_hash(LookFile, recipe).hex())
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

            return (
                lattice
                .samples()
                .bind(sampled)
                .bind(formed)
                .map(lattice.transform)
                .map(described)
                .bind(lambda table: LutOutput(format=LutFormat.clf()).written({path: table}, config=config))
                .map(lambda _: left)
            )

        return self.of(addon, scene).bind(lambda file: catch(msgspec.json.encode, exception=TypeError)(file).map_error(partial(Fault.of, Reason.UNWRITABLE, path)).bind(partial(tabled, file)))

    def read(self, path: Path, /) -> Outcome[LookFile | None]:
        """Reads the look a file holds, None for a transform file without one."""
        raw = PyOpenColorIO.Config.CreateRaw()

        def decoded(recipe: str) -> Outcome[LookFile]:
            try:
                return Ok(self.decoder.decode(zlib.decompress(base64.b64decode(recipe, validate=True))))
            except (ValueError, zlib.error, msgspec.DecodeError) as error:
                return Error(Fault.of(Reason.INVALID, path, error))

        def held(source: str) -> Outcome[LookFile | None]:
            return called(lambda: raw.getProcessor(PyOpenColorIO.FileTransform(src=source)).createGroupTransform().getFormatMetadata(), path).bind(
                lambda metadata: (
                    option.of_optional(next((recipe.getElementValue() for info in children(metadata, "Info") for recipe in children(info, RECIPE)), None)).map(decoded).default_value(Ok(None))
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


def picture_file(layer: StackLayer, /) -> tuple[str, ...]:
    """Returns the file of the image a layer shows, none for a sequence, tiles or a movie, which stay where they are."""
    match layer.source:
        case NodeSource(picture=PictureFile(path=path, settings=ImageSettings(source=None))) if path.lower().endswith(IMAGE_EXTENSIONS) and Path(bpy.path.abspath(path)).is_file():
            return (path,)
        case _:
            return ()


def shown(scene: bpy.types.Scene, view: SavedView, scope: ExitStack, /) -> Outcome[object]:
    """Shows a scene through a saved display and view."""
    return write(scene, {"display_settings.display_device": view.display}, scope=scope).bind(lambda _: view.settings.apply(scene.view_settings, scope=scope).outcome)


def relinked(addon: Addon, files: Mapping[str, bytes], look: SceneLook, /) -> Outcome[SceneLook]:
    """Points each effect and layer at its file: where it was if that file is unchanged, else a copy in the add-on's folder."""

    def placed(path: str, held: bytes) -> Outcome[tuple[str, str]]:
        original, name = Path(bpy.path.abspath(path)), Path(path)
        copy = addon.folder / "looks" / f"{name.stem}-{content_hash(LookFile, held).hex()[:12]}{name.suffix}"
        there = original.is_file() and read_bytes(original).to_option().filter(lambda current: current == held).is_some()
        return Ok((path, path)) if there else (Ok(copy) if copy.is_file() else atomic_write(copy, held)).map(lambda made: (path, str(made)))

    def moved(paths: Mapping[str, str], entry: Entry) -> Entry:
        named = {field: paths.get(path, path) for field, path in file_fields(entry.record).items()}
        return msgspec.structs.replace(entry, _record=msgspec.structs.replace(entry.record, **named)) if named else entry

    def renamed(paths: Mapping[str, str]) -> SceneLook:
        def placed(layer: StackLayer) -> StackLayer:
            source = layer.source
            if isinstance(source, NodeSource) and source.picture is not None:
                source = msgspec.structs.replace(source, picture=msgspec.structs.replace(source.picture, path=paths.get(source.picture.path, source.picture.path)))
            return msgspec.structs.replace(layer, source=source, _effects=tuple(moved(paths, entry) for entry in layer.effects))

        return msgspec.structs.replace(look, effects={name: moved(paths, held) for name, held in look.effects.items()}, stack=None if look.stack is None else look.stack.edited(placed))

    return accumulated(starmap(placed, files.items())).map(dict[str, str]).map(renamed)


def narrowed(stack: LayerStack, keeps: Callable[[Entry], bool], /) -> LayerStack | None:
    """The adjustment layers a stack shows with the effects a condition keeps, None when no effect is left."""
    layers = tuple(
        msgspec.structs.replace(layer, _effects=tuple(filter(keeps, layer.effects)))
        for layer in stack.composited()
        if isinstance(layer.source, Adjustment) and not layer.blend.masks and any(map(keeps, layer.effects))
    )
    return LayerStack(layers) if layers else None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LookFiles"]
