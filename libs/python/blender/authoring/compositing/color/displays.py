"""Display synchronization and HDR preview conditions."""

from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager
from typing import Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO
from rasm.image_data.color.views import bare_view, viewed

from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.compositing.color.origins import ColorOrigin, flow, linear_space
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.writes import written
from rasm.nodes.trees.ownership import owned
from rasm.rasters.color.identifiers import named_space
from rasm.rasters.color.processors import hdr, pq
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

DISPLAY_NODE: Final[Identifier] = "display"

# --- [TYPES] ----------------------------------------------------------------------------


class DisplayFollowing(msgspec.Struct, frozen=True, kw_only=True):
    """Display device subscription writing the scene display into matching `CompositorNodeConvertToDisplay` entries."""

    entries: Callable[[Identity, bpy.types.Scene], Iterable[bpy.types.SceneCompositorEffect]] | None = None
    on_match: Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect, bpy.types.CompositorNodeConvertToDisplay, DisplayView], Outcome[bool]] | None = None
    node_key: Identifier = DISPLAY_NODE

    @contextmanager
    def acquisitions(self, identity: Identity, /) -> Generator[Acquisitions]:
        """Defers display synchronization until after the device change."""

        def scene_followed(scene: bpy.types.Scene) -> Outcome[bool]:
            selected = self.entries(identity, scene) if self.entries is not None else None
            held = {node: entry for entry, node in display_nodes(identity, scene, entries=selected, node_key=self.node_key)}
            on_match = self.on_match

            def synced(matched: tuple[tuple[bpy.types.CompositorNodeConvertToDisplay, DisplayView], ...]) -> Outcome[bool]:
                return Ok(bool(matched)) if on_match is None else accumulated(on_match(identity, scene, held[node], node, view) for node, view in matched).map(lambda _: bool(matched))

            return followed(scene, held).bind(synced)

        def sync_displays() -> Outcome[Option[str]]:
            return accumulated(map(scene_followed, bpy.data.scenes)).map(lambda changed: Some("Follow Display Device") if any(changed) else NOTHING)

        with identity.scheduler.deferred(sync_displays) as defer:

            def notified() -> Outcome[None]:
                defer()
                return Ok(None)

            settings = bpy.types.ColorManagedDisplaySettings
            yield (Subscription(owner=settings, setting=settings.bl_rna.properties["display_device"], body=notified),)


class HdrWindow(Condition, frozen=True, kw_only=True):
    """Window showing HDR color while the context scene's preview forms an HDR frame, PQ alone under `absolute`."""

    absolute: bool = False

    def formed(self, context: bpy.types.Context) -> bool:
        """Whether the context scene's preview forms the frame into an HDR display space, absolute PQ under `absolute`, without mutating RNA or sampling curves."""

        def preview(scene: bpy.types.Scene) -> Option[PyOpenColorIO.ColorSpace]:
            config = PyOpenColorIO.GetCurrentConfig()
            source: Option[ColorOrigin] = linear_space(config)
            entries = (entry for entry in scene.compositor_effects if entry.enable_for_preview)
            match flow(config, entries, source).default_value(source):
                case Some(DisplayView() as view):
                    return view.colorspace(config)
                case Some(str(name)):
                    return named_space(config, name).filter(lambda space: not space.isData()).bind(lambda _: bare_view(scene).colorspace(config))
                case _:
                    return NOTHING

        return option.of_optional(context.scene).bind(preview).filter(pq if self.absolute else hdr).is_some()

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return self.formed(context) and any(window.support_hdr_color for window in option.of_optional(context.window).to_list())

    @property
    @override
    def message(self) -> str:
        return f"frame formed for {'PQ' if self.absolute else 'HDR'} display in window with HDR color"


# --- [OPERATIONS] -----------------------------------------------------------------------


def followed(scene: bpy.types.Scene, nodes: Iterable[bpy.types.CompositorNodeConvertToDisplay]) -> Outcome[tuple[tuple[bpy.types.CompositorNodeConvertToDisplay, DisplayView], ...]]:
    """Writes the scene display device to each display node showing another, returning each written node with the view Blender matched."""
    display = str(scene.display_settings.display_device)
    return accumulated(written(node, ("display_settings", "display_device"), display).map(lambda _: (node, viewed(node))) for node in nodes if node.display_settings.display_device != display)


def display_nodes(
    identity: Identity, scene: bpy.types.Scene, /, *, entries: Iterable[bpy.types.SceneCompositorEffect] | None = None, node_key: Identifier = DISPLAY_NODE
) -> tuple[tuple[bpy.types.SceneCompositorEffect, bpy.types.CompositorNodeConvertToDisplay], ...]:
    """Returns compositor effects in stack order owning a `CompositorNodeConvertToDisplay` node at `node_key`."""
    candidates = scene.compositor_effects if entries is None else entries
    return tuple(
        (entry, node)
        for entry in candidates
        if (group := entry.node_group) is not None
        if isinstance(node := owned(group, identity.manifest.id).get(node_key), bpy.types.CompositorNodeConvertToDisplay)
    )


def scene_view(
    identity: Identity,
    scene: bpy.types.Scene,
    /,
    *,
    reader: Callable[[Identity, bpy.types.Scene], Outcome[Option[DisplayView]]] | None = None,
    entries: Iterable[bpy.types.SceneCompositorEffect] | None = None,
    node_key: Identifier = DISPLAY_NODE,
) -> Outcome[DisplayView]:
    """Returns the earliest formation entry's view, else the scene's view."""
    match reader:
        case None:
            return Ok(viewed(next((node for _, node in display_nodes(identity, scene, entries=entries, node_key=node_key)), scene)))
        case _:
            return reader(identity, scene).map(lambda found: found.default_with(lambda: viewed(scene)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DISPLAY_NODE", "DisplayFollowing", "HdrWindow", "display_nodes", "followed", "scene_view"]
