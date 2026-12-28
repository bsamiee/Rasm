"""A finish kept outside a scene, with the working space its colors were picked in."""

from collections.abc import Mapping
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
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.color.working_space import converted
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.operations.blending import Blend
from rasm.compositing.preparation.render import StagedRender
from rasm.compositing.stacks.layers import IMAGE_OUTPUT, LayerStack, RenderPass, StackLayer
from rasm.compositing.stacks.recombination import Recombined
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.records.fields import Name
from rasm.records.transactions import commit, unwrap
from rasm.render.capture.color_origins import origin_space, output_origin
from rasm.render.compositor_effects import Enabled
from rasm.render.execution.render import private, RenderCall
from rasm.render.execution.replay import COLOR_PASS, LayerPasses, Tile
from rasm.render.formats import OutputFormat

# --- [VALUES] ---------------------------------------------------------------------------

PICTURE: Final = "Picture"

# --- [TYPES] ----------------------------------------------------------------------------


type Finish = SceneLook | LayerStack | StackLayer | Entry


@final
class SceneLook[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Everything that finishes a scene: its effects by name in stack order, and the layer stack that runs with the evaluations it runs in."""

    effects: Mapping[Name, Entry[R]] = {}
    stack: LayerStack[R] | None = None
    enables: frozenset[Enabled] = frozenset(Enabled)

    @property
    def entries(self) -> tuple[Entry[R], ...]:
        """Every effect, those of the layer stack first."""
        layers = () if self.stack is None else self.stack.walked()
        return (*(entry for layer in layers for entry in layer.effects), *self.effects.values())

    @classmethod
    def read(cls, effects: SceneEffects, /) -> "Outcome[SceneLook]":
        """Reads what finishes a scene, as the artist left it."""
        stack = SceneStacks(effects).find().to_option().to_optional()
        layers: Outcome[LayerStack | None] = Ok(None) if stack is None else stack.read()
        return combined(effects.read(), layers).map(lambda held, found: SceneLook(effects=held, stack=found, enables=frozenset(Enabled) if stack is None else Enabled.read(stack.owner)))

    def write(self, effects: SceneEffects, /, *, files: bool = True, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives a scene this finish in place of its own, answering whether anything changed.

        An effect or a layer that keeps its name or key keeps its keyframes. Effects the look lacks go once the rest is in place, which no scope takes back.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """
        stacks, stack = SceneStacks(effects), LayerStack() if self.stack is None else self.stack
        with ExitStack() as rollback:
            layered = partial(stacks.write, stack, enables=self.enables, files=files, scope=rollback) if stack.layers or stacks.entries() else lambda: Ok(False)
            placed = effects.write(self.effects, scope=rollback).bind(lambda wrote: layered().map(lambda changed: wrote or changed))
            done = commit(placed, rollback, scope)
        leaving = tuple(held.owner.name for held in effects.entries() if held.owner.name not in self.effects)
        return done.bind(lambda wrote: accumulated(map(effects.remove, leaving)).map(lambda _: wrote or bool(leaving)))


@final
class Look[T: Finish](msgspec.Struct, frozen=True, kw_only=True):
    """The finish of a scene, a stack, a layer or an effect with every value it holds, as a file or a preset keeps it.

    `working_space` is the interop ID of the colorspace its colors are in, linear Rec.709 unless stated.
    """

    content: T
    working_space: str = "lin_rec709_scene"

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

    def encode(self) -> bytes:
        """Writes the look as JSON that a caller can put inside a file of its own."""
        return msgspec.json.encode(self, order="deterministic")

    def converted(self) -> Outcome[T]:
        """Returns the finish with its colors in the working space of the open file."""
        return converted(self.content, self.working_space, bpy.data.colorspace.working_space_interop_id, PyOpenColorIO.GetCurrentConfig())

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
        return combined(self.converted().bind(_pictorial), linear).bind(partial(_graded, image, catalog, config, namespace, frame))

    def matches(self, content: T, /) -> Outcome[bool]:
        """Whether a finish read from the open file holds the values of the look, in the single precision Blender stores them with."""
        return self.converted().map(lambda own: _stored(own) == _stored(content))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _pictorial(content: Finish, /) -> Outcome[SceneLook]:
    """Returns a finish as a picture alone can show it, or a fault for each layer and effect that reads more of a render."""
    match content:
        case SceneLook():
            look = content
        case Entry():
            look = SceneLook(effects={PICTURE: msgspec.structs.replace(content, enables=frozenset(Enabled))})
        case StackLayer():
            look = SceneLook(stack=LayerStack((content,)))
        case LayerStack():
            look = SceneLook(stack=content)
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
            left = output_origin(config, (entry for entry in scene.compositor_effects if entry.enable_for_render)).bind(partial(origin_space, config))
            space = present(SceneLook, "colorspace of its result", left)
            shown = slice(None) if image.alpha_channel is not None else slice(3)
            return combined(space, pixels(OpenImageIO.ImageBuf(str(target)))).map(lambda name, values: msgspec.structs.replace(image, pixels=values[..., shown], colorspace=name))

        call = RenderCall(write=True, passes=lambda _scene, _frame: Ok(passes))
        placed = write(scene, settings).bind(lambda _: look.write(SceneEffects(scene, catalog, namespace), files=False))
        return placed.bind(lambda _: StagedRender(catalog=catalog).render(scene, call, namespace=namespace)).bind(lambda _: read())


def _stored(content: Finish, /) -> object:
    """Values of a finish as Blender stores them, without the keys a stack gives and with what an entry leaves open filled in."""

    def filled(entry: Entry) -> Entry:
        return msgspec.structs.replace(entry, blend=entry.blend or Blend(), enables=frozenset(Enabled) if entry.enables is None else entry.enables)

    def held(value: object) -> object:
        match value:
            case float():
                return float(numpy.float32(value))
            case dict():
                return {name: held(inner) for name, inner in value.items() if name != "key"}
            case list() | tuple():
                return tuple(map(held, value))
            case _:
                return value

    layers = () if not isinstance(content, SceneLook) or content.stack is None else content.stack.layers
    parts = (*content.effects.values(), *layers) if isinstance(content, SceneLook) else content.layers if isinstance(content, LayerStack) else (content,)
    return tuple(held(msgspec.to_builtins(filled(part) if isinstance(part, Entry) else msgspec.structs.replace(part, _effects=tuple(map(filled, part.effects))))) for part in parts)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Look", "SceneLook"]
