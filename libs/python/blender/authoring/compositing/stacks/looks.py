"""A finish kept outside a scene, with the working space its colors were picked in."""

from collections.abc import Collection, Mapping
from contextlib import ExitStack
from functools import partial
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from types import GenericAlias
from typing import Final, final, Self

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.color.working_space import converted
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.preparation.render import StagedRender
from rasm.compositing.stacks.layers import IMAGE_OUTPUT, LayerStack, NodeSource, RenderPass, StackLayer, stored
from rasm.compositing.stacks.recombination import Recombined
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.packed import PackedImage
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason, typed
from rasm.records.fields import Name
from rasm.records.transactions import commit, unwrap
from rasm.render.capture.color_origins import origin_space, output_origin
from rasm.render.compositor_effects import Enabled, render_effects
from rasm.render.execution.render import private, RenderCall
from rasm.render.execution.replay import COLOR_PASS, LayerPasses, Tile
from rasm.render.formats import OutputFormat

# --- [VALUES] ---------------------------------------------------------------------------

PICTURE: Final = "Picture"

# --- [TYPES] ----------------------------------------------------------------------------


type Finish = SceneLook | LayerStack | StackLayer | Entry


@final
class SceneLook[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Everything that finishes a scene: its effects by name in stack order, and the layer stack that runs with the evaluations it runs in.

    `None` for the evaluations leaves those a scene runs its stack in. `brought` names the effects that came with a look the scene took, which go with the next one.
    A file that states anything else is refused, as one of a layer stack alone would read as a look that takes every layer away.
    """

    effects: Final[Mapping[Name, Entry[R]]] = {}
    stack: Final[LayerStack[R] | None] = None
    enables: frozenset[Enabled] | None = None
    brought: tuple[Name, ...] = ()

    @property
    def entries(self) -> tuple[Entry, ...]:
        """Every effect, those of the layer stack first."""
        layers = () if self.stack is None else self.stack.walked()
        return (*(entry for layer in layers for entry in layer.effects), *self.effects.values())

    @classmethod
    def read(cls, effects: SceneEffects, /) -> "Outcome[SceneLook]":
        """Reads what finishes a scene, as the artist left it."""
        stack = SceneStacks(effects).find().to_option().to_optional()
        layers: Outcome[LayerStack | None] = Ok(None) if stack is None else stack.read()
        return combined(effects.read(), layers, brought(effects)).map(
            lambda held, found, names: SceneLook(effects=held, stack=found, enables=None if stack is None else Enabled.read(stack.owner), brought=tuple(name for name in names if name in held))
        )

    def write(self, effects: SceneEffects, /, *, replaced: Collection[Name] | None = None, files: bool = True, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives a scene this finish in place of its own, answering whether anything changed.

        An effect or a layer that keeps its name or key keeps its keyframes. Effects the look lacks go once the rest is in place, which no scope takes back.

        Args:
            effects: Effects of the scene.
            replaced: Names of the effects that go where the look lacks them, every one while `None`.
            files: Whether a new layer stack writes its layers to a file.
            scope: Scope that undoes a success too when it closes.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """
        stacks, stack = SceneStacks(effects), LayerStack() if self.stack is None else self.stack
        with ExitStack() as rollback:
            layered = partial(stacks.write, stack, enables=self.enables, files=files, scope=rollback) if stack.layers or stacks.entries() else lambda: Ok(False)
            placed = effects.write(self.effects, scope=rollback).bind(lambda wrote: layered().map(lambda changed: wrote or changed))
            done = commit(placed.bind(lambda wrote: bring(effects, self.brought, scope=rollback).map(lambda _: wrote)), rollback, scope)
        names = tuple(held.owner.name for held in effects.entries())
        leaving = tuple(name for name in names if name not in self.effects and (replaced is None or name in replaced))
        return done.bind(lambda wrote: effects.clear(leaving).map(lambda gone: wrote or gone))

    def take(self, effects: SceneEffects, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives a scene this look in place of the last one it took, answering whether anything changed.

        Its layers become those of the stack. Its effects join those of the scene, one of the same name taking the values, and go again with the next look. Every other effect stays,
        and so does the one that forms the picture for a display, which comes with any effect that reads the finished picture.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """
        look = self.seated(effects)
        return brought(effects).bind(lambda names: msgspec.structs.replace(look, brought=tuple(look.effects)).write(effects, replaced=names, scope=scope))

    def seated(self, effects: SceneEffects, /) -> Self:
        """Returns the look with each effect that runs one at a time under the name of the one a scene has in its place."""
        catalog = effects.catalog
        names = {catalog.rank(held.effect): held.owner.name for held in effects.entries() if catalog.exclusive(held.effect)}

        def seat(name: Name, entry: Entry) -> Name:
            return catalog.find(type(entry.record)).to_option().filter(catalog.exclusive).map(lambda effect: names.get(catalog.rank(effect), name)).default_value(name)

        return msgspec.structs.replace(self, effects={seat(name, entry): entry for name, entry in self.effects.items()})

    def mixed(self, share: float, /) -> Self:
        """Returns the look with every effect mixed at a share of its opacity."""
        return msgspec.structs.replace(self, effects={name: entry.mixed(share) for name, entry in self.effects.items()}, stack=None if self.stack is None else self.stack.mixed(share))

    def within(self, look: "SceneLook", /) -> Self:
        """Returns the part of this finish a look speaks of, to compare the two: the layers, its effects and those of the look before it, and the evaluations where it states them."""
        spoken = {name: entry for name, entry in self.effects.items() if name in look.effects or name in self.brought}
        return msgspec.structs.replace(self, effects=spoken, enables=None if look.enables is None else self.enables)


@final
class Look[T: Finish](msgspec.Struct, frozen=True, kw_only=True):
    """The finish of a scene, a stack, a layer or an effect with every value it holds, as a file or a preset keeps it.

    `working_space` is the interop ID of the colorspace its colors are in, linear Rec.709 unless stated. `pictures` are those of its layers that no file of their own holds,
    which `packed` reads from the open file and `opened` packs into another one.
    """

    content: T
    working_space: str = "lin_rec709_scene"
    pictures: tuple[PackedImage, ...] = ()

    @classmethod
    def of(cls, content: T, /) -> Self:
        """Keeps a finish as the open file holds it."""
        return cls(content=content, working_space=bpy.data.colorspace.working_space_interop_id)

    @staticmethod
    def decoder[C: Finish](catalog: EffectCatalog, content: type[C], /) -> "msgspec.json.Decoder[Look[C]]":
        """Returns the decoder of looks over a catalog's effects, which presets take as it is."""
        return msgspec.json.Decoder(GenericAlias(Look, (GenericAlias(content, (catalog.form,)),)))

    @staticmethod
    def decode[C: Finish](raw: bytes, catalog: EffectCatalog, content: type[C], /) -> "Outcome[Look[C]]":
        """Reads the JSON `encode` wrote, a fault for text no look of these effects has."""
        return catch(Look.decoder(catalog, content).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.UNREADABLE, Look))

    def encode(self) -> Outcome[bytes]:
        """Writes the look `packed`, as JSON that a caller can put inside a file of its own, its effects in the order they run."""
        return self.packed().map(msgspec.json.encode)

    def packed(self) -> Outcome[Self]:
        """Returns the look with each picture of its layers that the open file packs, generated or has painted on, for another file to open."""
        held = {picture.image for picture in self.pictures}
        names = dict.fromkeys(name for layer in stack_of(self.content).walked() for name in held_images(layer) if name not in held)
        images = accumulated(name.resolve(bpy.types.Image) for name in names)
        pictures = images.bind(lambda found: accumulated(PackedImage.of(image) for image in found if image.source != "VIEWER"))
        return pictures.map(lambda added: msgspec.structs.replace(self, pictures=(*self.pictures, *added)))

    def converted(self) -> Outcome[T]:
        """Returns the finish with its colors in the working space of the open file, and each of its pictures by the name it has there, or its own while it is not there."""
        return self._read(accumulated(picture.found().map(lambda image, picture=picture: (picture.image, picture.image if image is None else IdName.of(image))) for picture in self.pictures))

    def opened(self, *, scope: ExitStack | None = None) -> Outcome[T]:
        """Returns the finish as `converted` does, with every picture in the open file. The scope removes those that were not there."""
        return self._read(accumulated(picture.placed(scope=scope).map(lambda image, picture=picture: (picture.image, IdName.of(image))) for picture in self.pictures))

    def _read(self, names: Outcome[tuple[tuple[IdName, IdName], ...]], /) -> Outcome[T]:
        colored = converted(self.content, self.working_space, bpy.data.colorspace.working_space_interop_id, PyOpenColorIO.GetCurrentConfig())
        return combined(colored, names).bind(lambda content, rows: typed(type(content), Look, pictured(content, dict(rows))) if rows else Ok(content))

    def graded(self, image: ImageFile, catalog: EffectCatalog, /, *, namespace: str, frame: int = 1) -> Outcome[ImageFile]:
        """Puts the look on a finished picture, in a scene of its own that is gone afterwards.

        Layers that read view layers all read the picture. A stack without any works on the picture beneath it.

        Args:
            image: Picture with its colorspace.
            catalog: Catalog the effects of the look are from.
            namespace: Owner of the groups built for it.
            frame: Frame of effects that move, such as grain.

        Returns:
            The picture at its size, in the colorspace the look leaves it in, or the faults of a colorspace, an effect or the render, and of each layer and
            effect that reads what a finished picture lacks, as depth.
        """
        config = PyOpenColorIO.GetCurrentConfig()
        linear = space_processor(config, image.colorspace, PyOpenColorIO.ROLE_SCENE_LINEAR)
        with ExitStack() as scope:
            return combined(self.opened(scope=scope).bind(_pictorial), linear).bind(partial(_graded, image, catalog, config, namespace, frame))

    def matches(self, content: T, /) -> Outcome[bool]:
        """Whether a finish read from the open file holds the values of the look. An effect of a scene goes without its name, as that is another one where the scene had it already."""

        def shown(held: Finish) -> object:
            match held:
                case SceneLook(effects=effects, stack=stack, enables=enables):
                    return tuple(map(stored, effects.values())), None if stack is None or not stack.layers else (stored(stack), enables)
                case _:
                    return stored(held)

        return self.converted().map(lambda own: shown(own) == shown(content))


# --- [OPERATIONS] -----------------------------------------------------------------------


def brought(effects: SceneEffects, /) -> Outcome[tuple[Name, ...]]:
    """Reads the names of the effects that came with the look a scene took last. One that has another name since then is the artist's own."""
    return _brought(effects).read(effects.scene).map(lambda held: held.default_value(()))


def bring(effects: SceneEffects, names: tuple[Name, ...], /, *, scope: ExitStack) -> Outcome[None]:
    """Has a scene keep which of its effects came with its look, until the scope takes it back."""
    record, scene = _brought(effects), effects.scene

    def kept(before: tuple[Name, ...]) -> Outcome[None]:
        if before == names:
            return Ok(None)
        scope.callback(record.write, scene, before)
        return record.write(scene, names)

    return brought(effects).bind(kept)


def _brought(effects: SceneEffects, /) -> RecordProperty[tuple[Name, ...]]:
    return RecordProperty.of(effects.namespace, "look_effects", msgspec.msgpack.Decoder(tuple[Name, ...]))


def stack_of(content: Finish, /) -> LayerStack:
    """Returns the layers of a finish as a stack, an empty one for an effect."""
    match content:
        case SceneLook(stack=LayerStack() as stack) | (LayerStack() as stack):
            return stack
        case StackLayer():
            return LayerStack((content,))
        case _:
            return LayerStack()


def held_images(layer: StackLayer, /) -> tuple[IdName, ...]:
    """Returns the image a layer names, as one with a file of its own goes by that."""
    match layer.source:
        case NodeSource(settings={"image": IdName() as name}):
            return (name,)
        case _:
            return ()


def pictured(content: Finish, names: Mapping[IdName, IdName], /) -> Finish:
    """Returns a finish whose layers name other images."""

    def shown(layer: StackLayer) -> StackLayer:
        match layer.source:
            case NodeSource(settings={"image": IdName() as name} as settings) as source if name in names:
                return msgspec.structs.replace(layer, source=msgspec.structs.replace(source, settings={**settings, "image": names[name]}))
            case _:
                return layer

    match content:
        case SceneLook(stack=LayerStack() as stack):
            return msgspec.structs.replace(content, stack=stack.edited(shown))
        case LayerStack():
            return content.edited(shown)
        case StackLayer():
            return stack_of(content).edited(shown).layers[0]
        case _:
            return content


def _pictorial(content: Finish, /) -> Outcome[SceneLook]:
    """Returns a finish as a picture alone can show it, or a fault for each layer and effect that reads more of a render."""
    match content:
        case SceneLook():
            look = content
        case Entry():
            look = SceneLook(effects={PICTURE: msgspec.structs.replace(content, enables=frozenset(Enabled))})
        case StackLayer() | LayerStack():
            look = SceneLook(stack=stack_of(content))
    layers = () if look.stack is None else tuple(look.stack.walked())
    pictures = tuple(layer for layer in layers if isinstance(layer.source, RenderPass) and layer.source.output == IMAGE_OUTPUT)
    refused = partial(Fault.of, Reason.OUTSIDE, "A finished picture")
    others = (layer for layer in layers if layer not in pictures and isinstance(layer.source, RenderPass | Recombined))
    reading = (entry for entry in look.entries if (request := entry.record.requested) is not None and (request.passes or request.engines))
    faults = (
        *(Error(refused(layer.name, member="layers that read the picture of a view layer")) for layer in others),
        *(Error(refused(type(entry.record), member="effects that read no render pass")) for entry in reading),
    )
    beneath = () if pictures else (StackLayer(PICTURE, RenderPass(layer=PICTURE)),)
    return accumulated(faults).map(lambda _: msgspec.structs.replace(look, stack=LayerStack((*beneath, *look.stack.layers)) if look.stack is not None and layers else None))


def _graded(image: ImageFile, catalog: EffectCatalog, config: PyOpenColorIO.Config, namespace: str, frame: int, look: SceneLook, linear: PyOpenColorIO.CPUProcessor, /) -> Outcome[ImageFile]:
    """Renders a scene whose view layers answer with the picture, under the finish, and reads what it wrote."""
    height, width = image.pixels.shape[:2]
    aspect = image.header.get_float_attribute("PixelAspectRatio", 1.0)
    tile = Tile(planes=((COLOR_PASS, image.transformed(linear, PyOpenColorIO.ROLE_SCENE_LINEAR).rgba()),))
    sources = () if look.stack is None else tuple(layer.source.layer for layer in look.stack.walked() if isinstance(layer.source, RenderPass))
    names = tuple(dict.fromkeys(sources or (PICTURE,)))
    passes = dict.fromkeys(names, LayerPasses(passes=(COLOR_PASS,), tiles=lambda _: (Ok(tile),)))
    before = frozenset(block.session_uid for block in bpy.data.all_ids)

    with ExitStack() as scope, TemporaryDirectory(dir=bpy.app.tempdir) as folder:
        scope.callback(lambda: unwrap(remove_ids(tuple(block for block in bpy.data.all_ids if block.session_uid not in before))))
        target = Path(folder, "graded.exr")
        scene, camera = bpy.data.scenes.new(PICTURE), bpy.data.objects.new(PICTURE, bpy.data.cameras.new(PICTURE))
        scope.enter_context(private(scene))
        scene.collection.objects.link(camera)
        scene.view_layers[0].name = names[0]
        for name in names[1:]:
            scene.view_layers.new(name)
        settings: dict[str, Value | BpyStruct] = {
            "camera": camera,
            "frame_current": frame,
            "render.resolution_x": width,
            "render.resolution_y": height,
            "render.resolution_percentage": 100,
            "render.pixel_aspect_x": max(1.0, aspect),
            "render.pixel_aspect_y": max(1.0, 1.0 / aspect),
            "render.use_sequencer": False,
            "render.compositor_device": "CPU",
            "render.compositor_precision": "FULL",
            "render.use_file_extension": False,
            "render.filepath": os.fsdecode(bpy.path.template_escape(str(target))),
            **OutputFormat.lossless().members("render.image_settings"),
        }

        def read() -> Outcome[ImageFile]:
            left = output_origin(config, render_effects(scene)).bind(partial(origin_space, config))
            space = present(SceneLook, "colorspace of its result", left)
            shown = slice(None) if image.alpha_channel is not None else slice(3)
            return combined(space, pixels(OpenImageIO.ImageBuf(str(target)))).map(lambda name, values: msgspec.structs.replace(image, pixels=values[..., shown], colorspace=name))

        call = RenderCall(write=True, passes=lambda _scene, _frame: Ok(passes))
        placed = write(scene, settings).bind(lambda _: look.write(SceneEffects(scene, catalog, namespace), files=False))
        return placed.bind(lambda _: StagedRender(catalog=catalog).render(scene, call, namespace=namespace)).bind(lambda _: read())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Look", "SceneLook", "bring", "brought"]
