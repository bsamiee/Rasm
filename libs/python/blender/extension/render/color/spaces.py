"""Blender 5.4 file and project colorspaces, view/display settings with white balance and curve mapping, display-following subscriptions, and pure graph color-origin tracing."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
from functools import cache, cached_property, partial, reduce
from itertools import starmap, takewhile
from pathlib import Path
import shutil
from types import MappingProxyType
from typing import Annotated, Final, Literal, override, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.authoring import ConfigBuild
from rasm.imaging.color.colorimetry import WhitePoint
from rasm.imaging.color.processors import called, color_space, DisplayView, hdr, pq, WorkingSpace
from rasm.records import accumulated, combined, committed, Fault, files_copied, folder_made, joined, Name, Outcome, Reason

from ...commands.operators import Call, Done, Empty, Operator
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Subscription
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.paths import id_data, RnaPath, Struct
from ...data.rna.snapshots import assigned
from ...nodes.graph import member_paths, Members
from ...nodes.interface import interface_sockets, owned, socket_at
from ...nodes.reconcile import active_output, feeds

# --- [TYPES] ----------------------------------------------------------------------------

type ColorSpace = Annotated[Name, Descriptor(root=bpy.types.ColorManagedInputColorspaceSettings, prop=bpy.types.ColorManagedInputColorspaceSettings.bl_rna.properties["name"])]
type EmulationMode = Literal["OFF", "AUTO"]
type OcioConfigSource = Literal["BLENDER_OCIO", "OCIO", "PROJECT", "BLENDER", "FALLBACK"]
type ProjectOcioConfig = Literal["BLENDER", "ACES_2_0_STUDIO", "ACES_1_3_STUDIO", "PATH"]
type ColorOrigin = str | DisplayView
type TraceState = tuple[bpy.types.NodeSocket, tuple[bpy.types.CompositorNodeGroup, ...]]

# --- [CONSTANTS] ------------------------------------------------------------------------

CONFIGURED: Final = Setting(
    descriptor=Descriptor(root=bpy.types.BlendData, owner=("colorspace",), prop=bpy.types.BlendFileColorspace.bl_rna.properties["is_missing_opencolorio_config"]), accepted=(False,)
)
DISPLAY_NODE: Final[Key] = "display"
EXPOSURE: Final = Descriptor.of(bpy.types.ColorManagedViewSettings, ("exposure",), bpy.types.FloatProperty).prop
NO_LOOK: Final[str] = "None"
TINT_PER_DUV: Final = 3000.0
CURVE_SAMPLES: Final = 1024

# --- [MODELS] ---------------------------------------------------------------------------


class FileColorspace(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 `bpy.data.colorspace` snapshot naming the blend file's working colorspace and OCIO source."""

    working_space: str
    working_space_interop_id: str
    ocio_config_source: OcioConfigSource
    ocio_config_path: str
    is_failed_opencolorio_config: bool
    is_missing_opencolorio_config: bool

    @classmethod
    def current(cls) -> Self:
        """Reads the active blend file's native Blender 5.4 colorspace state from `bpy.data.colorspace`."""
        space = bpy.data.colorspace
        return cls(
            working_space=str(space.working_space),
            working_space_interop_id=space.working_space_interop_id,
            ocio_config_source=space.ocio_config_source,
            ocio_config_path=space.ocio_config_path,
            is_failed_opencolorio_config=space.is_failed_opencolorio_config,
            is_missing_opencolorio_config=space.is_missing_opencolorio_config,
        )

    @property
    def working(self) -> WorkingSpace:
        """Explicit `WorkingSpace` carrying interop ID when present."""
        return WorkingSpace(name=self.working_space, interop_id=self.working_space_interop_id or None)


class ProjectColorspace(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 `bpy.data.project` OpenColorIO configuration snapshot."""

    ocio_config: ProjectOcioConfig
    ocio_config_path: str

    @classmethod
    def current(cls) -> Option[Self]:
        """Reads the active Blender 5.4 project's OCIO configuration from `bpy.data.project` when a project is open."""
        return option.of_optional(bpy.data.project).map(lambda project: cls(ocio_config=project.ocio_config, ocio_config_path=project.ocio_config_path))


class Settings(msgspec.Struct, frozen=True, kw_only=True):
    """Host settings record with unset members keeping the host's values, nested records standing for pointer members."""

    def members(self, owner: RnaPath = ()) -> Members:
        """Set members by path under `owner`, nested records flattened to their member paths."""
        return {
            path: value
            for name, held in msgspec.structs.asdict(self).items()
            for path, value in (held.members((*owner, name)).items() if isinstance(held, Settings) else (((*owner, name), held),) if isinstance(held, bool | int | float | str) else ())
        }


class DisplaySettings(Settings, frozen=True, kw_only=True):
    """`ColorManagedDisplaySettings` members."""

    display_device: str | msgspec.UnsetType = msgspec.UNSET
    emulation: EmulationMode | msgspec.UnsetType = msgspec.UNSET


class ViewSettings(Settings, frozen=True, kw_only=True):
    """`ColorManagedViewSettings` members, the white point left to the temperature and tint it derives from."""

    view_transform: str | msgspec.UnsetType = msgspec.UNSET
    look: str | msgspec.UnsetType = msgspec.UNSET
    exposure: float | msgspec.UnsetType = msgspec.UNSET
    gamma: float | msgspec.UnsetType = msgspec.UNSET
    use_curve_mapping: bool | msgspec.UnsetType = msgspec.UNSET
    use_white_balance: bool | msgspec.UnsetType = msgspec.UNSET
    white_balance_temperature: float | msgspec.UnsetType = msgspec.UNSET
    white_balance_tint: float | msgspec.UnsetType = msgspec.UNSET


class ColorManagement(Settings, frozen=True, kw_only=True):
    """Display and view settings of one color-managed owner, keeping host-only display `emulation`."""

    display_settings: DisplaySettings = DisplaySettings()
    view_settings: ViewSettings = ViewSettings()
    emulation: EmulationMode | msgspec.UnsetType = msgspec.UNSET

    @override
    def members(self, owner: RnaPath = ()) -> Members:
        """Returns host display and view member paths, writing host-only `emulation` under `display_settings` when set."""
        display = (
            msgspec.structs.replace(self.display_settings, emulation=self.emulation)
            if self.emulation is not msgspec.UNSET and self.display_settings.emulation is msgspec.UNSET
            else self.display_settings
        )
        return {**display.members((*owner, "display_settings")), **self.view_settings.members((*owner, "view_settings"))}

    @classmethod
    def of(cls, view: DisplayView, /, *, emulation: EmulationMode = "AUTO") -> "ColorManagement":
        """Returns the settings a view forms through, including Blender 5.4 white balance, curve toggle, and display emulation."""
        wb = view.white_balance
        return cls(
            display_settings=DisplaySettings(display_device=view.display, emulation=emulation),
            view_settings=ViewSettings(
                view_transform=view.view,
                look=NO_LOOK if view.looks_override is None else view.looks_override,
                exposure=view.exposure,
                gamma=view.gamma,
                use_curve_mapping=view.curve_lut is not None,
                use_white_balance=wb is not None,
                white_balance_temperature=wb.temperature if wb is not None else msgspec.UNSET,
                white_balance_tint=tint_of(wb) if wb is not None else msgspec.UNSET,
            ),
            emulation=emulation,
        )


class ConfigView(msgspec.Struct, frozen=True, kw_only=True):
    """View transform an installation adds from its operation's process space."""

    name: str
    description: str
    transform: Callable[[], Outcome[PyOpenColorIO.Transform]]
    space: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR

    def view_transform(self, config: PyOpenColorIO.Config) -> Outcome[PyOpenColorIO.ViewTransform]:
        """Builds a scene-referred view around the operation's working space."""
        return combined(
            lambda transform, space: PyOpenColorIO.ViewTransform(
                referenceSpace=PyOpenColorIO.REFERENCE_SPACE_SCENE,
                name=self.name,
                description=self.description,
                fromReference=PyOpenColorIO.GroupTransform([
                    PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_INTERCHANGE_SCENE, dst=space),
                    transform,
                    PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY),
                ]),
            ),
            self.transform(),
            color_space(config, self.space).map(PyOpenColorIO.ColorSpace.getName),
        )


class ConfigInstall(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Application OCIO rows and views installed over Blender's bundled configuration."""

    build: ConfigBuild = msgspec.field(default_factory=ConfigBuild)
    views: tuple[ConfigView, ...] = ()

    @property
    def folder(self) -> Path:
        """User configuration folder Blender reads on start in place of its bundled one."""
        return Path(bpy.utils.user_resource("DATAFILES", path="colormanagement"))

    @property
    def merged(self) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
        """Bundled base configuration and the application build with the views and prior installation's views kept."""
        base, earlier = (str(Path(folder, "config.ocio")) for folder in (bpy.utils.system_resource("DATAFILES", path="colormanagement"), self.folder))  # ty: ignore[missing-attribute]

        def kept(config: PyOpenColorIO.Config, rows: tuple[PyOpenColorIO.ViewTransform, ...], prior: Option[PyOpenColorIO.Config]) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
            build = msgspec.structs.replace(self.build, view_transforms=(*self.build.view_transforms, *rows))
            return prior.map(lambda installed: build.keeping(config, installed)).default_value(Ok(build)).map(lambda held: (config, held))

        return called(PyOpenColorIO.Config.CreateFromFile, base, base).bind(
            lambda config: joined(
                partial(kept, config),
                accumulated(view.view_transform(config) for view in self.views),
                Some(earlier).filter(lambda path: Path(path).is_file()).map(lambda path: called(PyOpenColorIO.Config.CreateFromFile, path, path).map(Some)).default_value(Ok(NOTHING)),
            )
        )

    def staged(self, stage: Path) -> Outcome[PyOpenColorIO.Config]:
        """Stages full build in caller's resource scope."""
        return self.merged.bind(lambda parts: parts[1].staged(parts[0], stage))

    def written(self, identity: Identity) -> Outcome[Path]:
        """Installs the complete configuration Blender reads on restart."""
        kept = self.folder / identity.manifest.id

        def staged(stage: Path) -> Outcome[object]:
            prior = kept if kept.is_dir() else self.folder
            return (
                self
                .staged(stage)
                .bind(lambda config: committed(stage / "config.ocio", config.serialize().encode()))
                .bind(lambda _: files_copied(((prior, stage / identity.manifest.id),)) if prior.is_dir() else folder_made(stage / identity.manifest.id))
            )

        return committed(self.folder, staged).map(lambda folder: folder / "config.ocio")

    def restored(self, identity: Identity) -> Outcome[Path]:
        """Restores the folder content the first installation replaced."""
        kept = self.folder / identity.manifest.id
        return (
            Ok(kept)
            .filter_with(Path.is_dir, lambda _: Fault.of(Reason.ABSENT, self.folder, member=f"{identity.manifest.name} installation"))
            .bind(
                lambda held: (
                    committed(self.folder, lambda stage: files_copied(((held, stage),)))
                    if any(held.iterdir())
                    else catch(shutil.rmtree, exception=OSError)(self.folder).map(lambda _: self.folder).map_error(partial(Fault.of, Reason.UNWRITABLE, self.folder))
                )
            )
        )

    def install_config(self, call: Call[Empty]) -> Outcome[Done]:
        """Install extension view transforms read on restart."""
        return self.written(call.identity).map(lambda path: Done(notes=(("INFO", f"Installed {path}, restart Blender to read it"),)))

    def remove_config(self, call: Call[Empty]) -> Outcome[Done]:
        """Restore the color configuration the first installation replaced, read on restart."""
        return self.restored(call.identity).map(lambda path: Done(notes=(("INFO", f"Restored {path}, restart Blender to read it"),)))

    @cached_property
    def installing(self) -> Operator[Empty]:
        """Command installing the build."""
        return Operator(form=Empty, run=self.install_config, options=frozenset())

    @cached_property
    def removing(self) -> Operator[Empty]:
        """Command restoring the configuration the first installation replaced."""
        return Operator(form=Empty, run=self.remove_config, options=frozenset())

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns install and restore commands."""
        return (self.installing, self.removing)


class DisplayFollowing(msgspec.Struct, frozen=True, kw_only=True):
    """Display device subscription writing the scene display into matching `CompositorNodeConvertToDisplay` entries."""

    entries: Callable[[Identity, bpy.types.Scene], Iterable[bpy.types.SceneCompositorEffect]] | None = None
    on_match: Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect, bpy.types.CompositorNodeConvertToDisplay, DisplayView], Outcome[bool]] | None = None
    node_key: Key = DISPLAY_NODE

    @contextmanager
    def acquisitions(self, identity: Identity, /) -> Generator[Acquisitions]:
        """Subscribes to `ColorManagedDisplaySettings.display_device`, deferring node synchronization via `identity.scheduler`."""

        def scene_followed(scene: bpy.types.Scene) -> Outcome[bool]:
            selected = self.entries(identity, scene) if self.entries is not None else None
            held = {node: entry for entry, node in displays(identity, scene, entries=selected, node_key=self.node_key)}

            def synced(node: bpy.types.CompositorNodeConvertToDisplay, view: DisplayView) -> Outcome[bool]:
                return self.on_match(identity, scene, held[node], node, view) if self.on_match is not None else Ok(True)

            return followed(scene, held).bind(lambda matched: accumulated(starmap(synced, matched)).map(lambda results: bool(matched) or any(results)))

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
        config = PyOpenColorIO.GetCurrentConfig()
        source: Option[ColorOrigin] = linear_space(config)
        return (
            option
            .of_optional(context.scene)
            .bind(
                lambda scene: (
                    flow(config, (entry for entry in scene.compositor_effects if entry.enable_for_preview), source)
                    .default_value(source)
                    .bind(lambda origin: Some(origin) if isinstance(origin, DisplayView) else Some(bare_view(scene)).filter(lambda _: not config.getColorSpace(origin).isData()))
                )
            )
            .bind(lambda view: view.colorspace(config))
            .filter(pq if self.absolute else hdr)
            .is_some()
        )

    @override
    def holds(self, context: bpy.types.Context, item: Option[Struct] = NOTHING) -> bool:
        return self.formed(context) and any(window.support_hdr_color for window in option.of_optional(context.window).to_list())

    @property
    @override
    def message(self) -> str:
        return f"frame formed for {'PQ' if self.absolute else 'HDR'} display in window with HDR color"


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FILE_AND_PROJECT]


def file_colorspace() -> FileColorspace:
    """Reads Blender 5.4 `bpy.data.colorspace` state for the active blend file."""
    return FileColorspace.current()


def project_colorspace() -> Option[ProjectColorspace]:
    """Reads Blender 5.4 `bpy.data.project` OCIO configuration when a project is open."""
    return ProjectColorspace.current()


# --- [COLORS]


def white_of(temperature: float, tint: float) -> WhitePoint:
    """Returns white of a Blender temperature and tint, the tint `TINT_PER_DUV` per unit Duv."""
    return WhitePoint(temperature=temperature, duv=tint / TINT_PER_DUV)


def tint_of(white: WhitePoint) -> float:
    """Returns the Blender tint of `white`."""
    return white.duv * TINT_PER_DUV


def sampled_curve_mapping(mapping: bpy.types.CurveMapping, *, samples: int = CURVE_SAMPLES) -> NDArray[numpy.float32]:
    """Samples an initialized Blender `ColorManagedViewSettings.curve_mapping` onto a read-only `(samples, 3)` float32 RGB LUT over `[0, 1]` without mutating RNA (exact for `STANDARD` tone)."""
    curves = tuple(mapping.curves)
    grid = numpy.linspace(0.0, 1.0, samples, dtype=numpy.float64)
    black = tuple(float(channel) for channel in mapping.black_level)
    white = tuple(float(channel) for channel in mapping.white_level)

    def channel_lut(channel: int) -> NDArray[numpy.float32]:
        span = max(white[channel] - black[channel], 1e-6)
        normalized = (grid - black[channel]) / span
        combined_vals = tuple(mapping.evaluate(curves[3], float(value)) for value in normalized) if len(curves) > 3 else tuple(float(value) for value in normalized)
        channel_curve = curves[channel] if channel < len(curves) else curves[0]
        return numpy.fromiter((mapping.evaluate(channel_curve, value) for value in combined_vals), dtype=numpy.float32, count=samples)

    table = numpy.ascontiguousarray(numpy.stack(tuple(map(channel_lut, range(3))), axis=-1), dtype=numpy.float32)
    table.setflags(write=False)
    return table


# --- [VIEWS]


def bare_view(holder: bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay | bpy.types.ImageFormatSettings) -> DisplayView:
    """Reads only display and view transform from `holder` without sampling curves or validating white balance."""
    match holder:
        case bpy.types.bpy_struct(view_settings=bpy.types.ColorManagedViewSettings(view_transform=view), display_settings=bpy.types.ColorManagedDisplaySettings(display_device=display)):
            return DisplayView(display=display, view=view)
        case _:
            raise TypeError(holder)


def viewed(holder: bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay | bpy.types.ImageFormatSettings) -> DisplayView:
    """Reads an owner's OCIO display, view, look, exposure, gamma, and Blender 5.4 white balance and curve mapping."""
    match holder:
        case bpy.types.bpy_struct(view_settings=bpy.types.ColorManagedViewSettings() as view_settings, display_settings=bpy.types.ColorManagedDisplaySettings(display_device=display)):
            white_balance = (
                catch(white_of, exception=msgspec.ValidationError)(view_settings.white_balance_temperature, view_settings.white_balance_tint).to_option().to_optional()
                if view_settings.use_white_balance
                else None
            )
            curve_lut = sampled_curve_mapping(view_settings.curve_mapping) if view_settings.use_curve_mapping and view_settings.curve_mapping is not None else None
            return DisplayView(
                display=display,
                view=view_settings.view_transform,
                looks_override=None if view_settings.look == NO_LOOK else view_settings.look,
                exposure=view_settings.exposure,
                gamma=view_settings.gamma,
                white_balance=white_balance,
                curve_lut=curve_lut,
            )
        case _:
            raise TypeError(holder)


def displayed(scene: bpy.types.Scene, view: DisplayView, /, *, emulation: EmulationMode = "AUTO") -> Outcome[None]:
    """Writes a view to the scene in host order, preserving host display emulation."""
    return assigned(scene, member_paths(ColorManagement.of(view, emulation=emulation).members()))


def followed(scene: bpy.types.Scene, nodes: Iterable[bpy.types.CompositorNodeConvertToDisplay]) -> Outcome[tuple[tuple[bpy.types.CompositorNodeConvertToDisplay, DisplayView], ...]]:
    """Writes the scene display device to each display node showing another, returning each written node with the view Blender matched."""
    display = bare_view(scene).display
    return accumulated(written(node, ("display_settings", "display_device"), display).map(lambda _: (node, viewed(node))) for node in nodes if bare_view(node).display != display)


def displays(
    identity: Identity, scene: bpy.types.Scene, /, *, entries: Iterable[bpy.types.SceneCompositorEffect] | None = None, node_key: Key = DISPLAY_NODE
) -> tuple[tuple[bpy.types.SceneCompositorEffect, bpy.types.CompositorNodeConvertToDisplay], ...]:
    """Returns compositor effects in stack order owning a `CompositorNodeConvertToDisplay` node at `node_key`."""
    candidates = scene.compositor_effects if entries is None else entries
    return tuple(
        (entry, node)
        for entry in candidates
        for group in option.of_optional(entry.node_group).to_list()
        for node in option.of_optional(owned(group, identity).get(node_key)).bind(lambda found: option.of_optional(try_downcast(bpy.types.CompositorNodeConvertToDisplay, found))).to_list()
    )


def viewing(
    identity: Identity, scene: bpy.types.Scene, /, *, entries: Iterable[bpy.types.SceneCompositorEffect] | None = None, node_key: Key = DISPLAY_NODE
) -> bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay:
    """Returns the earliest owned `CompositorNodeConvertToDisplay` node in `scene`, else `scene` itself."""
    return next((node for _, node in displays(identity, scene, entries=entries, node_key=node_key)), scene)


def formed_view(
    identity: Identity,
    scene: bpy.types.Scene,
    /,
    *,
    reader: Callable[[Identity, bpy.types.Scene], Outcome[Option[DisplayView]]] | None = None,
    entries: Iterable[bpy.types.SceneCompositorEffect] | None = None,
    node_key: Key = DISPLAY_NODE,
) -> Outcome[Option[DisplayView]]:
    """Returns the earliest formation entry's view, Nothing without one."""
    if reader is not None:
        return reader(identity, scene)
    return Ok(option.of_optional(next((viewed(node) for _, node in displays(identity, scene, entries=entries, node_key=node_key)), None)))


def current_view(
    identity: Identity,
    scene: bpy.types.Scene,
    /,
    *,
    reader: Callable[[Identity, bpy.types.Scene], Outcome[Option[DisplayView]]] | None = None,
    entries: Iterable[bpy.types.SceneCompositorEffect] | None = None,
    node_key: Key = DISPLAY_NODE,
) -> Outcome[DisplayView]:
    """Returns the earliest formation entry's view, else the scene's view."""
    return formed_view(identity, scene, reader=reader, entries=entries, node_key=node_key).map(lambda found: found.default_with(lambda: viewed(scene)))


def entering_space(config: PyOpenColorIO.Config, entry: bpy.types.SceneCompositorEffect, identifier: str) -> Option[str]:
    """Returns a native entry input's encoding, Nothing for an unknown source."""
    source: Option[ColorOrigin] = linear_space(config)
    first = option.of_optional(entry.node_group).map(lambda tree: next((socket.identifier for socket in interface_sockets(tree)), None)).to_optional()
    return (
        id_data(bpy.types.Scene, entry)
        .bind(lambda scene: flow(config, (prior for prior in takewhile(lambda prior: prior != entry, scene.compositor_effects) if prior.enable_for_preview), source))
        .default_value(NOTHING)
        if identifier == first
        else source
    ).bind(lambda origin: origin_space(config, origin))


# --- [TRACES]


def origin_space(config: PyOpenColorIO.Config, origin: ColorOrigin) -> Option[str]:
    """Resolves a display formation to its native output colorspace."""
    return origin.colorspace(config).map(PyOpenColorIO.ColorSpace.getName) if isinstance(origin, DisplayView) else Some(origin)


def linear_space(config: PyOpenColorIO.Config) -> Option[str]:
    """Resolves the native scene-linear role, absent for a configuration without it."""
    return option.of_optional(config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR)).map(PyOpenColorIO.ColorSpace.getName)


def trace_origin(config: PyOpenColorIO.Config, tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, entering: Callable[[str], Option[ColorOrigin]]) -> Option[ColorOrigin]:
    """Resolves agreeing color origins over reachable links and group instances via pure cycle-guarded memoized traversal."""
    linear: Option[ColorOrigin] = linear_space(config)
    completed: dict[TraceState, Option[ColorOrigin]] = {}

    @cache
    def linked(owner: bpy.types.NodeTree) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
        return feeds((owner,))

    def sources(
        inlet: bpy.types.NodeSocket, stack: tuple[bpy.types.CompositorNodeGroup, ...], fed: Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]
    ) -> tuple[Option[ColorOrigin], tuple[TraceState, ...]]:
        match inlet.is_output, inlet.node, stack:
            case False, _, _:
                return linear, tuple((outlet, stack) for _, outlet in fed.get(inlet, ()))
            case _, bpy.types.Node(mute=True) as node, _:
                source = next((link.from_socket for link in node.internal_links if link.to_socket == inlet), None)
                return linear, ((source, stack),) if source is not None else ()
            case _, bpy.types.NodeGroupInput(), ():
                return entering(inlet.identifier), ()
            case _, bpy.types.NodeGroupInput(), (*enclosing, parent):
                source = socket_at(parent.inputs, inlet.identifier).to_option().to_optional()
                return NOTHING, ((source, tuple(enclosing)),) if source is not None else ()
            case _, bpy.types.CompositorNodeConvertToDisplay(inputs=bpy.types.bpy_prop_collection() as inputs) as display, _:
                invert = inputs["Invert"]
                return (NOTHING if invert in fed else linear if invert.default_value else Some(bare_view(display))), ()
            case _, bpy.types.CompositorNodeConvertColorSpace(to_color_space=name, to_interop_id=interop), _:
                target = str(interop) if str(interop) not in {"", "NONE"} else name
                return color_space(config, target).to_option().map(PyOpenColorIO.ColorSpace.getName).or_else_with(
                    lambda: option.of_optional(config.getColorSpace(name)).map(PyOpenColorIO.ColorSpace.getName)
                ), ()
            case _, bpy.types.CompositorNodeImage(image=bpy.types.Image(colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=True, name=name))), _:
                return Some(name), ()
            case _, bpy.types.CompositorNodeGroup(node_tree=bpy.types.NodeTree(is_missing=False) as inner) as node, _:
                source = active_output(inner).bind(lambda output: socket_at(output.inputs, inlet.identifier)).to_option().to_optional()
                return linear, ((source, (*stack, node)),) if source is not None else ()
            case _, bpy.types.Node() as node, _:
                return linear, tuple((held, stack) for held in node.inputs if isinstance(held, bpy.types.NodeSocketColor))
            case _:
                return linear, ()

    def resolve(state: TraceState, active: frozenset[TraceState]) -> Option[ColorOrigin]:
        if state in completed:
            return completed[state]
        if state in active:
            return NOTHING
        inlet, stack = state
        owner = tree if not stack else stack[-1].node_tree
        fed = linked(owner) if owner is not None else MappingProxyType({})
        fallback, children = sources(inlet, stack, fed)
        next_active = active | {state}

        def merge(acc: tuple[bool, Option[ColorOrigin]], child: TraceState) -> tuple[bool, Option[ColorOrigin]]:
            disagrees, agreed = acc
            if disagrees:
                return True, NOTHING
            value = resolve(child, next_active)
            if value.is_none():
                return True, NOTHING
            if agreed.is_some() and agreed != value:
                return True, NOTHING
            return False, agreed.or_else(value)

        if not children:
            result = fallback
        else:
            disagrees, agreed = reduce(merge, children, (False, NOTHING))
            result = NOTHING if disagrees else agreed
        completed[state] = result
        return result

    return resolve((socket, ()), frozenset())


def traced(config: PyOpenColorIO.Config, tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, entering: Callable[[str], Option[str]]) -> Option[str]:
    """Returns the colorspace reaching an input socket through effective links and native mute connections."""
    return trace_origin(config, tree, socket, entering).bind(lambda origin: origin_space(config, origin))


def flow(config: PyOpenColorIO.Config, entries: Iterable[bpy.types.SceneCompositorEffect], entering: Option[ColorOrigin]) -> Option[Option[ColorOrigin]]:
    """Propagates encoding until native output eligibility stops the effect stack."""

    def exited(entry: bpy.types.SceneCompositorEffect, incoming: Option[ColorOrigin]) -> Option[Option[ColorOrigin]]:
        match entry.node_group:
            case None | bpy.types.NodeTree(is_missing=True):
                return Some(incoming)
            case tree if isinstance(socket := next(interface_sockets(tree, "OUTPUT"), None), bpy.types.NodeTreeInterfaceSocketColor):
                first = next((item.identifier for item in interface_sockets(tree)), None)
                linear: Option[ColorOrigin] = linear_space(config)
                return Some(
                    active_output(tree)
                    .to_option()
                    .map(lambda output: trace_origin(config, tree, output.inputs[socket.identifier], lambda identifier: incoming if identifier == first else linear))
                    .default_value(linear)
                )
            case _:
                return NOTHING

    return reduce(lambda held, entry: held.bind(lambda origin: exited(entry, origin)), entries, Some(entering))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CONFIGURED",
    "DISPLAY_NODE",
    "EXPOSURE",
    "NO_LOOK",
    "ColorManagement",
    "ColorOrigin",
    "ColorSpace",
    "ConfigInstall",
    "ConfigView",
    "DisplayFollowing",
    "DisplaySettings",
    "EmulationMode",
    "FileColorspace",
    "HdrWindow",
    "OcioConfigSource",
    "ProjectColorspace",
    "ProjectOcioConfig",
    "Settings",
    "ViewSettings",
    "current_view",
    "displayed",
    "displays",
    "entering_space",
    "file_colorspace",
    "flow",
    "followed",
    "formed_view",
    "project_colorspace",
    "sampled_curve_mapping",
    "tint_of",
    "traced",
    "viewed",
    "viewing",
    "white_of",
]
