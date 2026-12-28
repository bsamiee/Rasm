"""A finish kept outside a scene, with the working space its colors were picked in."""

from collections.abc import Callable, Collection, Mapping
from contextlib import ExitStack
from functools import partial, reduce
from itertools import chain, count
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from types import GenericAlias
from typing import Final, final, Self
from uuid import uuid4

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.color.working_space import converted
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.preparation.render import StagedRender
from rasm.compositing.stacks.blocks import PackedBlock
from rasm.compositing.stacks.layers import IMAGE_OUTPUT, LayerStack, NodeSource, RenderPass, StackLayer, stored
from rasm.compositing.stacks.recombination import Recombined
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.animation import animated_paths
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import bpy_type, BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.packed import PackedImage
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, present, Reason, typed
from rasm.records.fields import Name
from rasm.records.hashes import content_hash
from rasm.records.transactions import commit, unwrap
from rasm.render.capture.color_origins import origin_space, output_origin
from rasm.render.compositor_effects import Enabled, move_effect, render_effects
from rasm.render.execution.render import private_render, RenderCall
from rasm.render.execution.replay import COLOR_PASS, LayerPasses, Tile
from rasm.render.formats import OutputFormat

# --- [VALUES] ---------------------------------------------------------------------------

PICTURE: Final = "Picture"

# --- [TYPES] ----------------------------------------------------------------------------


type Finish = SceneLook | LayerStack | StackLayer | Entry


class LastLook(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What the look a scene took last did to its effects: the names of those that came with it, and those of the artist it stands in for, with the evaluations they ran in."""

    brought: tuple[Name, ...] = ()
    aside: Mapping[Name, frozenset[Enabled]] = {}

    def arranged(self, effects: SceneEffects, scope: ExitStack, /) -> Outcome[bool]:
        """Puts each effect right ahead of the first one it stands in for, so that whatever reads the first of its kind reads the one that runs."""
        scene, catalog, placed = effects.scene, effects.catalog, {held.owner.name: held for held in effects.entries()}

        def moved(name: Name) -> Outcome[bool]:
            order, owner, rank = scene.compositor_effects, placed[name].owner, catalog.rank(placed[name].effect)
            index, target = order.find(name), min((order.find(other) for other in self.aside if other in placed and catalog.rank(placed[other].effect) == rank), default=len(order))
            if index <= target:
                return Ok(False)
            scope.callback(move_effect, scene, owner, index)
            return move_effect(scene, owner, target)

        return completed(moved(name) for name in self.brought if name in placed).map(any)


@final
class SceneLook[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """Everything that finishes a scene: its effects by name in stack order, and the layer stack that runs with the evaluations it runs in.

    `None` for the evaluations leaves those a scene runs its stack in. `last` is what the last look it took did to its effects.
    A file that states anything else is refused, as one of a layer stack alone would read as a look that takes every layer away.
    """

    effects: Final[Mapping[Name, Entry[R]]] = {}
    stack: Final[LayerStack[R] | None] = None
    enables: frozenset[Enabled] | None = None
    last: LastLook = LastLook()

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
        return combined(effects.read(), layers, last_look(effects)).map(
            lambda held, found, last: SceneLook(effects=held, stack=found, enables=None if stack is None else Enabled.read(stack.owner), last=last)
        )

    def write(self, effects: SceneEffects, /, *, files: bool = True, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives a scene this finish in place of its own, answering whether anything changed.

        An effect or a layer that keeps its name or key keeps its keyframes. Effects the look lacks go once the rest is in place, which no scope takes back.

        Args:
            effects: Effects of the scene.
            files: Whether a new layer stack writes its layers to a file.
            scope: Scope that undoes a success too when it closes.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """
        with ExitStack() as rollback:
            done = commit(self._laid(effects, files=files, scope=rollback), rollback, scope)
        return done.bind(lambda wrote: self._alone(effects, tuple(held.owner.name for held in effects.entries())).map(lambda gone: wrote or gone))

    def take(self, effects: SceneEffects, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives a scene this look in place of the last one it took, answering whether anything changed.

        Its layers become those of the stack. Its effects join those of the scene under names of their own, and go again with the next look. Every effect of the artist keeps its values.
        One the look stands in for is off meanwhile and runs again with the next look, as `joining` tells. The effect that forms the picture for a display stays once an effect
        that reads the finished picture brought it.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """

        def taken(last: LastLook, look: Self) -> Outcome[bool]:
            back = {name: flags for name, flags in last.aside.items() if name not in look.last.aside}
            owners = effects.scene.compositor_effects
            with ExitStack() as rollback:
                again = (Enabled.write(owners[name], flags, scope=rollback) for name, flags in back.items() if name in owners and not Enabled.read(owners[name]))
                flagged = accumulated((*(Enabled.write(owners[name], frozenset(), scope=rollback) for name in look.last.aside), *again))
                laid = flagged.bind(lambda ran: look._laid(effects, files=True, scope=rollback).bind(lambda wrote: look.last.arranged(effects, rollback).map(lambda moved: wrote or moved or any(ran))))
                done = commit(laid, rollback, scope)
            return done.bind(lambda wrote: look._alone(effects, last.brought).map(lambda gone: wrote or gone))

        return self.joining(effects).bind(lambda pair: taken(*pair))

    def joining(self, effects: SceneEffects, /, *, reserved: Collection[Name] = ()) -> Outcome[tuple[LastLook, Self]]:
        """Returns what the last look did to a scene, and this look as the scene takes it next.

        Each effect goes by a name that none of the artist's effects has. It stands in for one of theirs that holds the same controls, or that runs where one effect runs at a time.
        """
        catalog = effects.catalog

        def joined(last: LastLook, kinds: tuple[CompositorEffect, ...]) -> Outcome[tuple[LastLook, Self]]:
            own = tuple(held for held in effects.entries() if held.owner.name not in last.brought)
            stated = tuple(zip(kinds, self.effects.values(), strict=True))
            alone = frozenset(catalog.rank(effect) for effect in kinds if catalog.exclusive(effect))

            def stood_for(held: PlacedEffect) -> Outcome[bool]:
                if catalog.rank(held.effect) in alone:
                    return Ok(True)
                alike = tuple(entry.record for effect, entry in stated if effect.kind == held.effect.kind)
                if not alike:
                    return Ok(False)
                return animated_paths(held.owner).bind(
                    lambda paths: Ok(False) if paths else held.read().map(lambda found: any(stored(Entry(record)) == stored(Entry(found.record)) for record in alike))
                )

            def ran(owner: bpy.types.SceneCompositorEffect) -> frozenset[Enabled]:
                return Enabled.read(owner) or last.aside.get(owner.name, frozenset())

            def seated(found: tuple[bool, ...]) -> tuple[LastLook, Self]:
                names = self.seats(effects, last, reserved=reserved)
                trace = LastLook(brought=names, aside={held.owner.name: ran(held.owner) for held, aside in zip(own, found, strict=True) if aside})
                return last, msgspec.structs.replace(self, effects=dict(zip(names, self.effects.values(), strict=True)), last=trace)

            return accumulated(map(stood_for, own)).map(seated)

        return combined(last_look(effects), accumulated(catalog.find(type(entry.record)) for entry in self.effects.values())).bind(joined)

    def seats(self, effects: SceneEffects, last: LastLook, /, *, reserved: Collection[Name] = ()) -> tuple[Name, ...]:
        """Returns the name each effect of the look has in a scene after its last look: its own, or with a number where an effect of the artist holds that."""
        owners = {held.owner.name: held.effect.record for held in effects.entries() if held.owner.name in last.brought}
        taken = frozenset(effects.scene.compositor_effects.keys()).difference(owners).union(reserved)
        limit = Descriptor.of(bpy.types.SceneCompositorEffect, "name", bpy.types.StringProperty).prop.length_max

        def seated(names: tuple[Name, ...], name: Name) -> tuple[Name, ...]:
            def numbered(number: int) -> str:
                suffix = f".{number:03}"
                stem = name.encode()[: limit - 1 - len(suffix)].decode(errors="ignore") if limit else name
                return stem + suffix

            numbers = chain((name,), map(numbered, count(1)))
            return (*names, next(found for found in numbers if found not in taken and found not in names and (found not in owners or isinstance(self.effects[name].record, owners[found]))))

        return reduce(seated, self.effects, ())

    def _laid(self, effects: SceneEffects, /, *, files: bool, scope: ExitStack) -> Outcome[bool]:
        """Writes the effects, the layers and the trace of the look, answering whether an effect or a layer changed."""
        stacks, stack = SceneStacks(effects), LayerStack() if self.stack is None else self.stack
        layered = partial(stacks.write, stack, enables=self.enables, files=files, scope=scope) if stack.layers or stacks.entries() else lambda: Ok(False)
        placed = effects.write(self.effects, scope=scope).bind(lambda wrote: layered().map(lambda changed: wrote or changed))
        return placed.bind(lambda wrote: keep_look(effects, self.last, scope=scope).map(lambda _: wrote))

    def _alone(self, effects: SceneEffects, leaving: Collection[Name], /) -> Outcome[bool]:
        """Removes those of the named effects the look lacks."""
        return effects.clear(tuple(held.owner.name for held in effects.entries() if held.owner.name in leaving and held.owner.name not in self.effects))

    def mixed(self, share: float, /) -> Self:
        """Returns the look with every effect mixed at a share of its opacity."""
        return msgspec.structs.replace(self, effects={name: entry.mixed(share) for name, entry in self.effects.items()}, stack=None if self.stack is None else self.stack.mixed(share))

    def within(self, look: "SceneLook", effects: SceneEffects, /) -> Self:
        """Returns the part of this finish a look speaks of, to compare the two: the layers, its effects and those of the last look, and the evaluations where it states them."""
        brought, seats = self.last.brought, look.seats(effects, self.last)
        names = {*brought, *(seat if seat in brought else name for name, seat in zip(look.effects, seats, strict=True))}
        spoken = {name: entry for name, entry in self.effects.items() if name in names}
        return msgspec.structs.replace(self, effects=spoken, enables=None if look.enables is None else self.enables)


@final
class Look[T: Finish](msgspec.Struct, frozen=True, kw_only=True):
    """The finish of a scene, a stack, a layer or an effect with every value it holds, as a file or a preset keeps it.

    `working_space` is the interop ID of the colorspace its colors are in, linear Rec.709 unless stated. `pictures` are those of its layers that no file of their own holds,
    and `blocks` the masks, movie clips and fonts its layers show, which `packed` reads from the open file and `opened` brings into another one.
    """

    content: T
    working_space: str = "lin_rec709_scene"
    pictures: tuple[PackedImage, ...] = ()
    blocks: tuple[PackedBlock, ...] = ()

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
        """Packs generated, painted and embedded pictures, masks, clips and fonts for another file to open."""
        held = {(bpy.types.Image.__name__, picture.image) for picture in self.pictures} | {(block.kind, block.block) for block in self.blocks}
        named = dict.fromkeys(found for layer in stack_of(self.content).walked() for found in held_blocks(layer).values() if found not in held)
        images = accumulated(name.resolve(bpy.types.Image) for kind, name in named if kind == bpy.types.Image.__name__)
        pictures = images.bind(lambda found: accumulated(PackedImage.of(image) for image in found if image.source != "VIEWER"))
        shown = accumulated(name.resolve(kind).bind(PackedBlock.of) for kind in (bpy.types.Mask, bpy.types.MovieClip, bpy.types.VectorFont) for held_kind, name in named if held_kind == kind.__name__)
        return combined(pictures, shown).map(lambda added, blocks: msgspec.structs.replace(self, pictures=(*self.pictures, *added), blocks=(*self.blocks, *blocks)))

    def converted(self) -> Outcome[T]:
        """Returns the finish in the working space of the open file, with the local name of each data-block it already has."""
        return self._read(lambda held: held.found())

    def opened(self, *, scope: ExitStack | None = None) -> Outcome[T]:
        """Returns the finish as `converted` does, with every packed data-block in the open file. The scope removes those that were not there."""
        with ExitStack() as rollback:
            return commit(self._read(lambda held: held.placed(scope=rollback)), rollback, scope)

    def _read(self, brought: Callable[[PackedImage | PackedBlock], Outcome[bpy.types.ID | None]], /) -> Outcome[T]:
        colored = converted(self.content, self.working_space, bpy.data.colorspace.working_space_interop_id, PyOpenColorIO.GetCurrentConfig())
        carried = (*(((bpy.types.Image.__name__, picture.image), picture) for picture in self.pictures), *(((block.kind, block.block), block) for block in self.blocks))
        names = accumulated(brought(held).map(lambda found, key=key: (key, key[1] if found is None else IdName.of(found))) for key, held in carried)
        return combined(colored, names).bind(lambda content, rows: typed(type(content), Look, renamed(content, dict(rows))) if rows else Ok(content))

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

        return self._read(lambda held: held.found(compare=False) if isinstance(held, PackedBlock) else held.found()).map(lambda own: shown(own) == shown(content))


# --- [OPERATIONS] -----------------------------------------------------------------------


def last_look(effects: SceneEffects, /) -> Outcome[LastLook]:
    """Returns the effects a look brought that still have their names, and the artist's resting effects even after a rename."""

    def present_ones(last: LastLook, marks: dict[Name, bytes]) -> Outcome[LastLook]:
        def found(groups: tuple[tuple[Name, bytes], ...]) -> LastLook:
            current = dict(groups)
            brought = tuple(name for name in last.brought if name in marks and current.get(name) == marks[name])

            def resting(name: Name) -> Name | None:
                candidates = tuple(other for other, mark in groups if mark == marks.get(name))
                return name if name in candidates else candidates[0] if len(candidates) == 1 else None

            return LastLook(brought=brought, aside={owner: flags for name, flags in last.aside.items() if (owner := resting(name)) is not None})

        return _groups(effects).map(found)

    return _last_look(effects).read(effects.scene).bind(lambda held: held.map(lambda pair: present_ones(*pair)).default_with(lambda: Ok(LastLook())))


def keep_look(effects: SceneEffects, last: LastLook, /, *, scope: ExitStack) -> Outcome[None]:
    """Ties each name to the group it means in this scene, without adding a user to the group."""
    record, scene = _last_look(effects), effects.scene

    def kept(groups: tuple[tuple[Name, bytes], ...]) -> Outcome[None]:
        value = last, dict(groups)

        def stored_before(before: tuple[LastLook, dict[Name, bytes]] | None) -> Outcome[None]:
            if before == value or (before is None and last == LastLook()):
                return Ok(None)
            if before is None:
                scope.callback(record.remove, scene)
            else:
                scope.callback(record.write, scene, before)
            return record.write(scene, value)

        return record.read(scene).bind(lambda held: stored_before(held.to_optional()))

    return _groups(effects, last, scope).bind(kept)


def _groups(effects: SceneEffects, last: LastLook | None = None, scope: ExitStack | None = None, /) -> Outcome[tuple[tuple[Name, bytes], ...]]:
    """Reads group identities, assigning them only when a scene takes a look. A scene copy carries the same marks on its own groups."""
    record = RecordProperty.of(effects.namespace, "look_effect", msgspec.msgpack.Decoder(bytes))
    wanted = None if last is None else {*last.brought, *last.aside}

    def marked(tree: bpy.types.NodeTree, name: Name) -> Outcome[tuple[Name, bytes]]:
        def given() -> Outcome[bytes]:
            if not tree.is_editable:
                return Ok(content_hash(LastLook, IdName.of(tree)))
            if scope is None:
                return Ok(b"")
            mark = uuid4().bytes
            scope.callback(record.remove, tree)
            return record.write(tree, mark).map(lambda _: mark)

        return record.read(tree).bind(lambda held: held.map(Ok).default_with(given)).map(lambda mark: (name, mark))

    return accumulated(held.group.bind(partial(marked, name=held.owner.name)) for held in effects.entries() if wanted is None or held.owner.name in wanted)


def _last_look(effects: SceneEffects, /) -> RecordProperty[tuple[LastLook, dict[Name, bytes]]]:
    return RecordProperty.of(effects.namespace, "last_look", msgspec.msgpack.Decoder(tuple[LastLook, dict[Name, bytes]]))


def stack_of(content: Finish, /) -> LayerStack:
    """Returns the layers of a finish as a stack, an empty one for an effect."""
    match content:
        case SceneLook(stack=LayerStack() as stack) | (LayerStack() as stack):
            return stack
        case StackLayer():
            return LayerStack((content,))
        case _:
            return LayerStack()


def held_blocks(layer: StackLayer, /) -> Mapping[str, tuple[str, IdName]]:
    """Returns the data-blocks the node of a layer names by the member that holds each, with their type. An image with a file of its own goes by that."""
    match layer.source:
        case NodeSource(node=identifier, settings=settings, socket_blocks=sockets):
            members = bpy_type(bpy.types.Node, identifier).map(
                lambda kind: {prop.identifier: fixed.identifier for prop in kind.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty) and (fixed := prop.fixed_type) is not None}
            )
            kinds = {**members.default_value({}), **sockets}
            return {path: (kinds[path], value) for path, value in settings.items() if isinstance(value, IdName) and path in kinds}
        case _:
            return {}


def renamed(content: Finish, names: Mapping[tuple[str, IdName], IdName], /) -> Finish:
    """Returns a finish whose layers name other data-blocks, each by its type and name."""

    def shown(layer: StackLayer) -> StackLayer:
        match layer.source:
            case NodeSource(settings=settings) as source if changed := {path: names[key] for path, key in held_blocks(layer).items() if key in names}:
                return msgspec.structs.replace(layer, source=msgspec.structs.replace(source, settings={**settings, **changed}))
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
        scope.enter_context(private_render(scene))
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

__all__ = ["LastLook", "Look", "SceneLook"]
