"""Color origin across compositor nodes, groups and effect instances."""

from collections.abc import Callable, Iterable
from functools import cache, partial, reduce
from itertools import takewhile

import bpy
from expression import NOTHING, Nothing, Option, option, Some
import PyOpenColorIO

from rasm.datablocks.rna.structs import owning_id
from rasm.image_data.color import display_view
from rasm.nodes.trees.editing import active_output
from rasm.nodes.trees.links import feeds, interface_sockets, nested, socket_at, SocketOccurrence, upstream
from rasm.rasters.color.processors import named_space
from rasm.rasters.color.viewing import DisplayView
from rasm.records.iterables import reachable

# --- [OPERATIONS] -----------------------------------------------------------------------


def entering_space(config: PyOpenColorIO.Config, entry: bpy.types.SceneCompositorEffect, identifier: str) -> Option[str]:
    """Returns a native entry input's encoding, Nothing for an unknown source."""
    source: Option[str | DisplayView] = linear_space(config)
    first = option.of_optional(entry.node_group).map(lambda tree: next((socket.identifier for socket in interface_sockets(tree)), None)).to_optional()
    return (
        owning_id(entry, bpy.types.Scene)
        .bind(lambda scene: _followed(config, (prior for prior in takewhile(lambda prior: prior != entry, scene.compositor_effects) if prior.enable_for_preview), source))
        .default_value(NOTHING)
        if identifier == first
        else source
    ).bind(partial(origin_space, config))


def output_origin(config: PyOpenColorIO.Config, entries: Iterable[bpy.types.SceneCompositorEffect]) -> Option[str | DisplayView]:
    """Returns the colorspace or the display formation a rendered picture leaves these effects in, Nothing where parts of it differ or the source is unknown."""
    source: Option[str | DisplayView] = linear_space(config)
    return _followed(config, entries, source).default_value(source)


def origin_space(config: PyOpenColorIO.Config, origin: str | DisplayView) -> Option[str]:
    """Resolves a display formation to its native output colorspace."""
    return origin.colorspace(config).map(PyOpenColorIO.ColorSpace.getName) if isinstance(origin, DisplayView) else Some(origin)


def linear_space(config: PyOpenColorIO.Config) -> Option[str]:
    """Resolves the native scene-linear role, absent for a configuration without it."""
    return option.of_optional(config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR)).map(PyOpenColorIO.ColorSpace.getName)


def trace_origin(config: PyOpenColorIO.Config, tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, entering: Callable[[str], Option[str | DisplayView]]) -> Option[str | DisplayView]:
    """Follows linked sockets through groups and mute paths, returning an origin only when all sources agree."""
    linear: Option[str | DisplayView] = linear_space(config)
    fed = feeds(nested((tree,)))
    follow = upstream(fed)

    @cache
    def sources(state: SocketOccurrence) -> Option[str | DisplayView] | tuple[SocketOccurrence, ...]:
        node = state.node
        if (linked := follow(state)) is not None:
            return linked or (NOTHING if isinstance(node, bpy.types.NodeGroupInput) and state.groups else linear)
        match node:
            case bpy.types.NodeGroupInput():
                return entering(state.socket.identifier)
            case bpy.types.CompositorNodeConvertToDisplay(inputs=bpy.types.bpy_prop_collection() as inputs) as display:
                match inputs["Invert"]:
                    case bpy.types.NodeSocketBool() as invert if invert in fed:
                        return NOTHING
                    case bpy.types.NodeSocketBool(default_value=True):
                        return linear
                    case _:
                        return Some(display_view(display, adjusted=False))
            case bpy.types.CompositorNodeConvertColorSpace() as conversion:
                target = named_space(config, conversion.to_color_space, interop_id=str(conversion.to_interop_id))
                input_space = named_space(config, conversion.from_color_space, interop_id=str(conversion.from_interop_id)).filter(PyOpenColorIO.ColorSpace.isData)
                return target.filter(PyOpenColorIO.ColorSpace.isData).or_else(input_space).or_else(target).map(PyOpenColorIO.ColorSpace.getName)
            case bpy.types.CompositorNodeImage(image=bpy.types.Image(colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=True) as settings)):
                return named_space(config, settings.name, interop_id=str(settings.interop_id)).map(PyOpenColorIO.ColorSpace.getName)
            case _:
                return tuple(SocketOccurrence(held, state.groups) for held in node.inputs if isinstance(held, bpy.types.NodeSocketColor)) or linear

    start = SocketOccurrence(socket)
    completed: dict[SocketOccurrence, Option[str | DisplayView]] = {}
    for state in reachable((start,), lambda item: found if isinstance(found := sources(item), tuple) else (), postorder=True):
        match sources(state):
            case (first, *rest):
                initial = completed.get(first, NOTHING)
                completed[state] = initial if initial.is_some() and all(completed.get(child) == initial for child in rest) else NOTHING
            case Some() | Nothing() as origin:
                completed[state] = origin
            case _:
                completed[state] = NOTHING
    return completed[start]


def _followed(config: PyOpenColorIO.Config, entries: Iterable[bpy.types.SceneCompositorEffect], entering: Option[str | DisplayView]) -> Option[Option[str | DisplayView]]:
    """Follows an encoding through effects, Nothing once one of them has no color output, as Blender then shows the picture without any."""

    def exited(entry: bpy.types.SceneCompositorEffect, incoming: Option[str | DisplayView]) -> Option[Option[str | DisplayView]]:
        match entry.node_group:
            case None | bpy.types.NodeTree(is_missing=True):
                return Some(incoming)
            case tree if isinstance(socket := next(interface_sockets(tree, "OUTPUT"), None), bpy.types.NodeTreeInterfaceSocketColor):
                first = next((item.identifier for item in interface_sockets(tree)), None)
                return Some(
                    active_output(tree)
                    .bind(lambda output: socket_at(output.inputs, socket.identifier))
                    .map(lambda outlet: trace_origin(config, tree, outlet, lambda identifier: incoming if identifier == first else entering))
                    .to_option()
                    .default_value(entering)
                )
            case _:
                return NOTHING

    return reduce(lambda held, entry: held.bind(lambda origin: exited(entry, origin)), entries, Some(entering))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["entering_space", "origin_space", "output_origin"]
