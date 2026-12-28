"""What the graph of an effect reads beside its picture: declared inputs, render passes, and the frame and scale of the camera."""

from collections.abc import Callable, Iterator, Mapping
from functools import cached_property, partial
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import NOTHING, Option
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.compositing.effects.inputs import DerivedInputs, entry_values, path_key, Step
from rasm.compositing.operations.coordinates import FrameSpace, PixelGrid
from rasm.datablocks.rna.values import length_scale, Value
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.groups.definitions import group_input
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import Socket
from rasm.rasters.frames import Raster, Rectangle
from rasm.records.faults import Outcome, typed
from rasm.records.fields import Identifier
from rasm.render.files.nodes import OutputPorts
from rasm.render.resolution.overscan import base_framing
from rasm.render.resolution.regions import Framing

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Preview plane's native array size (height, width) and represented render framing."""

    size: tuple[int, int]
    framing: Framing


class GraphInputs(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Graph builder's entry input color, render layer, and group sockets by item key, toggled panels reading as their toggles."""

    addon: Addon
    config: PyOpenColorIO.Config
    color: Expr
    render: Expr
    sockets: Mapping[Identifier, Socket]
    camera: Callable[[], Outcome[Raster]]
    output_ports: OutputPorts = MappingProxyType({})
    rasters: Option[tuple[Raster, Raster]] = NOTHING
    preview: Option[PreviewFrame] = NOTHING

    def input(self, *path: Step) -> Expr:
        """Reads the declared group input at a key path in its native socket shape."""
        return group_input(self.sockets[path_key(*path)])

    def stock(self, *items: Interface | Socket) -> dict[str | int, Expr]:
        """Binds declared stock controls to their native node input identifiers."""
        return {stock.input: self.input(socket) for item in items for socket in (item.inputs if isinstance(item, Interface) else (item,)) for stock in socket.source.to_list()}

    @cached_property
    def space(self) -> FrameSpace:
        """Camera frame of the entry input."""

        def framed(rasters: tuple[Raster, Raster]) -> FrameSpace:
            data, camera = rasters
            width, height = data.bounds.right - data.bounds.left, data.bounds.top - data.bounds.bottom
            extent = combine_xyz(camera.bounds.right - camera.bounds.left, camera.bounds.top - camera.bounds.bottom)
            offset = (data.bounds.left - camera.bounds.left, data.bounds.bottom - camera.bounds.bottom)
            point = vector_math("MULTIPLY_ADD", PixelGrid.of(self.color).base, (width, height, 0.0), (*offset, 0.0))
            dx, dy = map(float, data.step)
            return FrameSpace(
                point=point,
                extent=extent,
                greater=math("DIVIDE", 1.0, dy),
                fraction=vector_math("DIVIDE", point, extent),
                scale=combine_xyz(1.0 / dx, 1.0 / dy),
                uv_scale=vector_math("DIVIDE", extent, (width, height, 1.0)),
                margin=combine_xyz((camera.bounds.left - data.bounds.left) / width, (camera.bounds.bottom - data.bounds.bottom) / height, 1.0),
            )

        return self.rasters.map(framed).default_with(lambda: FrameSpace.of(self.color, self.input(FRAME_ASPECT), self.input(FRAME_SCALE)))

    @cached_property
    def passes(self) -> Mapping[str, str]:
        """Native pass identifiers by output name."""
        return MappingProxyType({name: identifier for name, (identifier, _) in self.output_ports.items()})

    def layer(self, socket: str, socket_type: type[bpy.types.NodeSocket] | None = None) -> Expr:
        """Select a pass by name or identifier, using its native socket type by default."""
        identifier, kind = self.output_ports.get(socket) or next((port for port in self.output_ports.values() if port[0] == socket), (socket, bpy.types.NodeSocketColor))
        return self.render.at(identifier, socket_type or kind)

    def menu(self, *path: Step, cases: Mapping[MenuItem, Input], socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
        """Switches between terms in the declared menu order."""
        key = path_key(*path)
        socket = self.sockets[key]
        return menu_switch(group_input(socket), {item: cases[item] for item in socket.items}, socket_type=socket_type)


class CameraFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Pixel aspect, camera share of overscan, and meters per Blender unit, held by the hidden frame inputs."""

    aspect: float = 1.0
    scale: float = 1.0
    meters: float

    @property
    def values(self) -> dict[Identifier, Value]:
        """Frame input values by socket key."""
        return {FRAME_ASPECT.key: self.aspect, FRAME_SCALE.key: self.scale, FRAME_METERS.key: self.meters}

    @classmethod
    def read(cls, addon: Addon, entry: bpy.types.SceneCompositorEffect) -> Outcome[Self]:
        """Reads the frame inputs of an entry."""
        return entry_values(addon, entry, (socket.key for socket in FRAME), partial(typed, float)).map(
            lambda read: cls(aspect=read[FRAME_ASPECT.key], scale=read[FRAME_SCALE.key], meters=read[FRAME_METERS.key])
        )

    @classmethod
    def of(cls, addon: Addon, scene: bpy.types.Scene) -> Outcome[Self]:
        """Reads the pixel aspect, overscan camera share, and unit scale of a scene under the extension's frame size settings."""
        render = scene.render
        return base_framing(scene, addon.manifest.id).map(
            lambda base: cls(aspect=render.pixel_aspect_x / render.pixel_aspect_y, scale=1.0 if base is None else base.size[0] / render.resolution_x, meters=length_scale(scene.unit_settings))
        )

    def window(self, spec: OpenImageIO.ImageSpec) -> tuple[Rectangle, tuple[float, float]]:
        """Maps captured data window into original camera coordinates."""
        greater = max(spec.full_width * self.aspect, spec.full_height) * self.scale
        margin = (1.0 - self.scale) / 2.0
        return (
            Rectangle(
                left=(spec.x - spec.full_x - margin * spec.full_width) * self.aspect / greater,
                bottom=(spec.full_y + spec.full_height - spec.y - spec.height - margin * spec.full_height) / greater,
                right=(spec.x + spec.width - spec.full_x - margin * spec.full_width) * self.aspect / greater,
                top=(spec.full_y + spec.full_height - spec.y - spec.full_height * margin) / greater,
            ),
            (spec.full_width * self.scale * self.aspect / greater, spec.full_height * self.scale / greater),
        )


# --- [VALUES] ---------------------------------------------------------------------------

FRAME_ASPECT: Final = Socket(key="frame_aspect", kind=bpy.types.NodeSocketFloat, description="Pixel aspect", hide_in_modifier=True, default_value=1.0)
FRAME_SCALE: Final = Socket(key="frame_scale", kind=bpy.types.NodeSocketFloat, description="Camera share of overscan", hide_in_modifier=True, default_value=1.0)
FRAME_METERS: Final = Socket(key="frame_meters", kind=bpy.types.NodeSocketFloat, description="Meters per Blender unit", hide_in_modifier=True, default_value=1.0)
FRAME: Final = (FRAME_ASPECT, FRAME_SCALE, FRAME_METERS)

# --- [OPERATIONS] -----------------------------------------------------------------------


def declared_inputs(interface: Interface, /) -> Iterator[Socket | InterfacePanel]:
    """Yields input sockets and toggled panels in interface order."""
    return (item if isinstance(item, InterfacePanel) else item[0] for _, item, _, _ in interface.walked() if (item.toggle.is_some() if isinstance(item, InterfacePanel) else item[1] == "INPUT"))


# --- [COMPOSITION] ----------------------------------------------------------------------

FRAMING: Final = DerivedInputs(
    of=lambda addon, scene, _entry: CameraFrame.of(addon, scene).map(lambda frame: frame.values),
    sockets=FRAME,
    reads=(
        *((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in ("pixel_aspect_x", "pixel_aspect_y", "resolution_x", "resolution_y", "resolution_percentage")),
        *((bpy.types.UnitSettings, bpy.types.UnitSettings.bl_rna.properties[name]) for name in ("system", "scale_length")),
    ),
)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FRAME_ASPECT", "FRAME_METERS", "FRAME_SCALE", "FRAMING", "CameraFrame", "GraphInputs", "PreviewFrame"]
