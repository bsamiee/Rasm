"""Compositor graph inputs, camera framing, native socket addressing, and entry input snapshots."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import partial
from itertools import groupby
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import OpenImageIO
import PyOpenColorIO
from typing_extensions import TypeForm

from rasm.imaging.geometry.frames import Raster, Region
from rasm.records.faults import accumulated, Fault, Outcome, Reason, typed
from rasm.records.trees import Owner, Tree

from ...data.lifecycle.identity import Identity, Key
from ...data.rna.descriptors import converted_value, Descriptor, Value, written
from ...data.rna.paths import Native, rna, rna_definition, RnaPath, Struct
from ...data.rna.properties import length_scale
from ...data.rna.snapshots import Snapshot
from ...nodes.addressing import InterfaceKeys, runtime_properties, runtime_socket
from ...nodes.interface import Interface, InterfacePanel, item_key, Socket
from ...nodes.items import Choice, MenuItem
from ...nodes.terms import Expr, group_input, math, menu, Term, vector, xyz
from ..outputs.framing import FrameSize, Framing
from .coordinates import FrameSpace, PixelGrid

# --- [TYPES] ----------------------------------------------------------------------------


type Step = Key | int | Socket | InterfacePanel
type CompositorOwner = bpy.types.SceneCompositorEffect | bpy.types.CompositorStrip | bpy.types.SequencerCompositorModifierData

# --- [CONSTANTS] ------------------------------------------------------------------------


FRAME_ASPECT: Final = Socket(key="frame_aspect", kind=bpy.types.NodeSocketFloat, description="Pixel aspect", hide_in_modifier=True, default_value=1.0)


FRAME_SCALE: Final = Socket(key="frame_scale", kind=bpy.types.NodeSocketFloat, description="Camera share of overscan", hide_in_modifier=True, default_value=1.0)


FRAME_METERS: Final = Socket(key="frame_meters", kind=bpy.types.NodeSocketFloat, description="Meters per Blender unit", hide_in_modifier=True, default_value=1.0)


FRAME: Final = (FRAME_ASPECT, FRAME_SCALE, FRAME_METERS)

# --- [MODELS] ---------------------------------------------------------------------------


class DerivedInputs(msgspec.Struct, frozen=True, kw_only=True):
    """Hidden sockets written from scene values by key, rewritten when one of `reads` changes."""

    of: Callable[[Identity, bpy.types.Scene, CompositorOwner], Outcome[Mapping[Key, Value]]]
    sockets: tuple[Socket, ...] = ()
    reads: tuple[tuple[type[Struct], bpy.types.Property], ...] = ()


class CameraFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Pixel aspect, camera share of overscan, and meters per Blender unit, held by the hidden frame inputs."""

    aspect: float = 1.0
    scale: float = 1.0
    meters: float

    @property
    def values(self) -> dict[Key, Value]:
        """Frame input values by socket key."""
        return {FRAME_ASPECT.key: self.aspect, FRAME_SCALE.key: self.scale, FRAME_METERS.key: self.meters}

    @classmethod
    def read(cls, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[Self]:
        """Reads the frame inputs of an entry."""
        return entry_values(identity, entry, (socket.key for socket in FRAME), partial(typed, float)).map(
            lambda read: cls(aspect=read[FRAME_ASPECT.key], scale=read[FRAME_SCALE.key], meters=read[FRAME_METERS.key])
        )

    @classmethod
    def of(cls, identity: Identity, scene: bpy.types.Scene) -> Outcome[Self]:
        """Reads the pixel aspect, overscan camera share, and unit scale of a scene under the extension's frame size settings."""
        render = scene.render
        return (
            FrameSize()
            .bound(identity)
            .bind(lambda framed: framed.base(scene))
            .map(
                lambda base: cls(
                    aspect=render.pixel_aspect_x / render.pixel_aspect_y,
                    scale=base.map(lambda original: original.size[0] / render.resolution_x).default_value(1.0),
                    meters=length_scale(scene.unit_settings),
                )
            )
        )

    def window(self, spec: OpenImageIO.ImageSpec) -> tuple[Region, tuple[float, float]]:
        """Maps captured data window into original camera coordinates."""
        greater = max(spec.full_width * self.aspect, spec.full_height) * self.scale
        margin = (1.0 - self.scale) / 2.0
        return (
            Region(
                left=(spec.x - spec.full_x - margin * spec.full_width) * self.aspect / greater,
                bottom=(spec.full_y + spec.full_height - spec.y - spec.height - margin * spec.full_height) / greater,
                right=(spec.x + spec.width - spec.full_x - margin * spec.full_width) * self.aspect / greater,
                top=(spec.full_y + spec.full_height - spec.y - spec.full_height * margin) / greater,
            ),
            (spec.full_width * self.scale * self.aspect / greater, spec.full_height * self.scale / greater),
        )


class PreviewFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Preview plane's native array size (height, width) and represented render framing."""

    size: tuple[int, int]
    framing: Framing


class GraphInputs(msgspec.Struct, frozen=True, kw_only=True):
    """Graph builder's entry input color, render layer, and group sockets by item key, toggled panels reading as their toggles."""

    identity: Identity
    config: PyOpenColorIO.Config
    color: Expr
    render: Expr
    sockets: Mapping[Key, Socket]
    camera: Callable[[], Outcome[Raster]]
    passes: Mapping[str, str] = MappingProxyType({})
    rasters: Option[tuple[Raster, Raster]] = NOTHING
    preview: Option[PreviewFrame] = NOTHING

    def input(self, *path: Step) -> Expr:
        """Reads the declared group input at a key path in its native socket shape."""
        key = path_key(*path)
        return socket_input(self.sockets[key], key)

    def stock(self, *items: Interface | Socket) -> dict[str, Expr]:
        """Binds declared stock controls to their native node input identifiers."""
        return {stock.input: self.input(socket) for item in items for socket in (item.inputs if isinstance(item, Interface) else (item,)) for stock in socket.stock.to_list()}

    @property
    def space(self) -> FrameSpace:
        """Camera frame of the entry input."""

        def framed(rasters: tuple[Raster, Raster]) -> FrameSpace:
            data, camera = rasters
            width, height = data.bounds.right - data.bounds.left, data.bounds.top - data.bounds.bottom
            extent = xyz(camera.bounds.right - camera.bounds.left, camera.bounds.top - camera.bounds.bottom)
            offset = (data.bounds.left - camera.bounds.left, data.bounds.bottom - camera.bounds.bottom)
            point = vector("MULTIPLY_ADD", PixelGrid.of(self.color).base, (width, height, 0.0), (*offset, 0.0))
            dx, dy = map(float, data.step)
            return FrameSpace(
                point=point,
                extent=extent,
                greater=math("DIVIDE", 1.0, dy),
                fraction=vector("DIVIDE", point, extent),
                scale=xyz(1.0 / dx, 1.0 / dy),
                uv_scale=vector("DIVIDE", extent, (width, height, 1.0)),
                margin=xyz((camera.bounds.left - data.bounds.left) / width, (camera.bounds.bottom - data.bounds.bottom) / height, 1.0),
            )

        return self.rasters.map(framed).default_with(lambda: FrameSpace.of(self.color, self.input(FRAME_ASPECT), self.input(FRAME_SCALE)))

    def layer(self, socket: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor) -> Expr:
        """Reads one Render Layers output of the effect's pass request layer, in the shape of a color unless stated."""
        return self.render.at(self.passes.get(socket, socket), socket_type)

    def menu(self, *path: Step, cases: Mapping[MenuItem, Term], socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
        """Switches between terms in the declared menu order."""
        key = path_key(*path)
        socket = self.sockets[key]
        return menu(socket_input(socket, key), {item: cases[item] for item in socket.items}, socket_type=socket_type)


# --- [OPERATIONS] -----------------------------------------------------------------------


def declared_inputs(interface: Interface, /) -> Iterator[Socket | InterfacePanel]:
    """Yields input sockets and toggled panels in interface order."""
    return (item if isinstance(item, InterfacePanel) else item[0] for _, item, _, _ in interface.walked() if (item.toggle.is_some() if isinstance(item, InterfacePanel) else item[1] == "INPUT"))


def grouped(entry: CompositorOwner) -> Outcome[bpy.types.NodeTree]:
    """Returns the entry's group, absent before one is set."""
    return option.of_optional(entry.node_group).to_result_with(partial(Fault.of, Reason.ABSENT, entry, member="node_group"))


def input_sockets(keys: InterfaceKeys) -> dict[Key, bpy.types.NodeTreeInterfaceSocket]:
    """Returns live input sockets by declared key, including panel toggles."""
    return {key: socket for key, identifier in keys.sockets.items() if isinstance(socket := keys.live.get(identifier), bpy.types.NodeTreeInterfaceSocket) and socket.in_out == "INPUT"}


def inputs_of(entry: CompositorOwner) -> Outcome[Struct]:
    """Resolves the entry's generated `properties.inputs`, absent without a group."""
    return runtime_properties(entry, "inputs")


def interface_input(entry: CompositorOwner, identifier: str) -> Outcome[Struct]:
    """Resolves live entry input by interface socket identifier."""
    return runtime_socket(entry, identifier)


def path_key(*path: Step) -> Key:
    """Joins a declaration path into the item key its group input sits at, sockets and panels by their keys."""
    return item_key(*(part.key if isinstance(part, Socket | InterfacePanel) else part for part in path))


def entry_input(identity: Identity, entry: CompositorOwner, *path: Step) -> Outcome[Struct]:
    """Resolves the live entry input a declaration path ends at after interface rebuilds."""
    return InterfaceKeys.of_owner(entry, identity).bind(lambda keys: keys.bound(entry, path_key(*path)))


def entry_value(identity: Identity, entry: CompositorOwner, *path: Step) -> Outcome[Value]:
    """Reads the entry input value a declaration path ends at."""
    return entry_input(identity, entry, *path).bind(read_value)


def read_value(owner: Struct, /) -> Outcome[Value]:
    return Descriptor.resolve(owner, ("value",), bpy.types.Property).map(lambda descriptor: descriptor.read(owner))


def entry_values[T](identity: Identity, entry: CompositorOwner, keys: Iterable[Key], read: Callable[[Key, Value], Outcome[T]]) -> Outcome[Mapping[Key, T]]:
    """Reads and decodes requested keys in one interface pass, accumulating each key's faults in request order."""
    requested = tuple(keys)
    return (
        Ok(dict[Key, T]())
        if not requested
        else InterfaceKeys.of_owner(entry, identity).bind(
            lambda keys: accumulated(keys.bound(entry, key).bind(read_value).bind(lambda value: read(key, value)).map(lambda value: (key, value)) for key in requested).map(dict[Key, T])
        )
    )


def value[T](values: Mapping[Key, Value], form: TypeForm[T], /, *path: Step) -> Outcome[T]:
    """Reads the input value a declaration path ends at from values by item key, converted to form."""
    key = path_key(*path)
    return option.of_optional(values.get(key)).to_result_with(partial(Fault.of, Reason.ABSENT, "input values", member=key)).bind(lambda held: converted_value(held, form, key))


def toggled[T](values: Mapping[Key, Value], read: Callable[[], Outcome[T]], /, *path: Step) -> Outcome[Option[T]]:
    """Reads what the panel toggle a declaration path ends at gates: the read's value under an enabled toggle, `Nothing` under a disabled one."""
    return value(values, bool, *path).bind(lambda enabled: read().map(Some) if enabled else Ok(NOTHING))


def chosen[C: Choice](values: Mapping[Key, Value], choices: Iterable[C], /, *path: Step) -> Outcome[C]:
    """Reads the menu value a declaration path ends at as the enum member or case class whose item names it."""
    held = tuple(choices)
    return value(values, str, *path).bind(
        lambda name: MenuItem.member(held, name).to_result_with(partial(Fault.of, Reason.OUTSIDE, path_key(*path), name, member=", ".join(MenuItem.of(choice).name for choice in held)))
    )


def valued(snapshot_value: Snapshot) -> Mapping[Key, Value]:
    """Returns the input values of a capture by item key."""
    return {rna(key): held for key, owner in snapshot_value.tree.rows if key for name, held in owner.rows if name == ("value",)}


def under(prefix: Key, key: Key) -> bool:
    """Whether an item key sits under a prefix, every key under the empty prefix."""
    return not prefix or key == prefix or key.startswith(f"{prefix}_")


def regrouped(snapshot_value: Snapshot, owners: Mapping[RnaPath, Owner[Value, RnaPath, RnaPath]]) -> Snapshot:
    """Returns snapshot holding owners in order as the children of its root owner."""
    nested = frozenset(child for owner in owners.values() for child in owner.children)
    return msgspec.structs.replace(snapshot_value, tree=Tree(roots=((),), rows=(((), Owner[Value, RnaPath, RnaPath](children=tuple(key for key in owners if key not in nested))), *owners.items())))


def snapshot(values: Mapping[Key, Value], /) -> Snapshot:
    """Returns the capture holding input values by item key, the inverse of `valued`."""
    return regrouped(
        Snapshot(struct="SceneCompositorEffectInterfaceInputs", tree=Tree(roots=(), rows=())), {(key,): Owner[Value, RnaPath, RnaPath](rows=((("value",), held),)) for key, held in values.items()}
    )


def projected(values: Snapshot, routes: Iterable[tuple[Key, Key]], /) -> Snapshot:
    targets = {key: tuple(target for _, target in related) for key, related in groupby(sorted(routes), lambda route: route[0])}
    return regrouped(
        values,
        {
            (target, *path[1:]): msgspec.structs.replace(owner, children=tuple((target, *child[1:]) for child in owner.children))
            for path, owner in values.tree.rows
            if path and isinstance(path[0], str)
            for target in targets.get(path[0], ())
        },
    )


def captured(identity: Identity, entry: CompositorOwner, prefix: Key = "") -> Outcome[Snapshot]:
    """Captures the entry's input values at the item keys under a prefix, every key while empty."""
    return InterfaceKeys.of_owner(entry, identity).bind(
        lambda keys: (
            inputs_of(entry)
            .bind(lambda owner: Snapshot.capture(owner, inactive=True))
            .map(lambda values: projected(values, ((socket.identifier, key) for key, socket in input_sockets(keys).items() if under(prefix, key))))
        )
    )


def rebased(values: Snapshot, *routes: tuple[Key, Key]) -> Snapshot:
    """Projects selected input branches at their new prefixes, including multiple copies of one source branch."""
    return projected(
        values,
        (
            (key, item_key(target, key.removeprefix(source).removeprefix("_")))
            for key in dict.fromkeys(rna(path[:1]) for path, _ in values.tree.rows if path)
            for source, target in routes
            if under(source, key)
        ),
    )


def restored(identity: Identity, entry: CompositorOwner, values: Snapshot) -> Outcome[bool]:
    """Writes captured input values at the entry's item keys they name, answering whether any changed."""

    def placed(inputs: Native, keys: InterfaceKeys) -> Outcome[bool]:
        native = projected(values, ((key, socket.identifier) for key, socket in input_sockets(keys).items()))
        applied = msgspec.structs.replace(native, struct=rna_definition(inputs).identifier).apply(inputs)
        return applied.outcome.map(lambda _: bool(applied.written))

    return InterfaceKeys.of_owner(entry, identity).bind(lambda keys: inputs_of(entry).bind(lambda inputs: placed(inputs, keys)))


def defaulted(identity: Identity, entry: CompositorOwner, prefix: Key = "", *, values: Mapping[Key, Value] | None = None, keep: frozenset[Key] = frozenset()) -> Outcome[bool]:
    """Writes supplied values and native defaults to input keys under a prefix, keeping excluded keys."""
    return InterfaceKeys.of_owner(entry, identity).bind(
        lambda keys: assigned(
            entry,
            keys,
            {
                key: values[key] if values is not None and key in values else descriptor.read(socket)
                for key, socket in input_sockets(keys).items()
                if key not in keep and under(prefix, key)
                for descriptor in Descriptor.resolve(socket, ("default_value",), bpy.types.Property).to_option().to_list()
            },
        )
    )


def assigned(entry: CompositorOwner, keys: InterfaceKeys, values: Mapping[Key, Value], /) -> Outcome[bool]:
    return accumulated(keys.bound(entry, key).bind(lambda owner: written(owner, ("value",), val)).map(lambda wrote: wrote.is_some()) for key, val in values.items()).map(any)


def entered(identity: Identity, entry: CompositorOwner, values: Mapping[Key, Value]) -> Outcome[bool]:
    """Writes entry input values by interface key over one addressing pass, answering whether any changed."""
    return InterfaceKeys.of_owner(entry, identity).bind(lambda keys: assigned(entry, keys, values))


def socket_input(socket: Socket, key: Key = "") -> Expr:
    """Reads the declared socket type at its key or a prefixed key."""
    return group_input(key or socket.key, socket.base)


# --- [COMPOSITION] ----------------------------------------------------------------------


FRAMING: Final = DerivedInputs(
    of=lambda identity, scene, _entry: CameraFrame.of(identity, scene).map(lambda frame: frame.values),
    sockets=FRAME,
    reads=(
        *((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in ("pixel_aspect_x", "pixel_aspect_y", "resolution_x", "resolution_y", "resolution_percentage")),
        *((bpy.types.UnitSettings, bpy.types.UnitSettings.bl_rna.properties[name]) for name in ("system", "scale_length")),
    ),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "FRAME",
    "FRAME_ASPECT",
    "FRAME_METERS",
    "FRAME_SCALE",
    "FRAMING",
    "CameraFrame",
    "CompositorOwner",
    "DerivedInputs",
    "GraphInputs",
    "PreviewFrame",
    "Step",
    "captured",
    "chosen",
    "defaulted",
    "entered",
    "entry_input",
    "entry_value",
    "entry_values",
    "grouped",
    "inputs_of",
    "interface_input",
    "path_key",
    "rebased",
    "regrouped",
    "restored",
    "snapshot",
    "toggled",
    "value",
    "valued",
]
