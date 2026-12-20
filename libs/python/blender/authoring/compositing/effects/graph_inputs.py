"""Declared inputs and render passes available to effect graphs."""

from collections.abc import Callable, Iterator, Mapping
from types import MappingProxyType

import bpy
from expression import NOTHING, Option
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.camera_inputs import FRAME_ASPECT, FRAME_SCALE
from rasm.compositing.effects.inputs import path_key, Step
from rasm.compositing.operations.coordinates import FrameSpace, PixelGrid
from rasm.datablocks.ids.marks import Key
from rasm.nodes.expressions.choices import menu
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.expressions.terms import Expr, math, Term, vector, xyz
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.rasters.geometry.frames import Raster
from rasm.records.faults import Outcome
from rasm.render_outputs.framing.regions import Framing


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


def declared_inputs(interface: Interface, /) -> Iterator[Socket | InterfacePanel]:
    """Yields input sockets and toggled panels in interface order."""
    return (item if isinstance(item, InterfacePanel) else item[0] for _, item, _, _ in interface.walked() if (item.toggle.is_some() if isinstance(item, InterfacePanel) else item[1] == "INPUT"))


def socket_input(socket: Socket, key: Key = "") -> Expr:
    """Reads the declared socket type at its key or a prefixed key."""
    return group_input(key or socket.key, socket.base)


__all__ = ["GraphInputs", "PreviewFrame", "declared_inputs", "socket_input"]
