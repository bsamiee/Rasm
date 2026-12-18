"""Color-managed view and display settings records, scene, display node, and preview views, HDR window showing, Blender tint, and OCIO installation."""

from collections import deque
from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cache, cached_property, partial, reduce
from itertools import takewhile
from pathlib import Path
import shutil
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.imaging.color.authoring import ConfigBuild
from rasm.imaging.color.colorimetry import WhitePoint
from rasm.imaging.color.processors import called, color_space, DisplayView, hdr, pq, WorkingSpace
from rasm.records import accumulated, combined, committed, Fault, files_copied, folder_made, joined, Name, Outcome, Reason

from ...commands.operators import Call, Done, Empty, Operator
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.paths import id_data, RnaPath, Struct
from ...data.rna.snapshots import assigned
from ...nodes._addressing import interface_sockets
from ...nodes._desired import member_paths, Members
from ...nodes._trees import active_output, feeds, socket_at

# --- [TYPES] ----------------------------------------------------------------------------

type ColorSpace = Annotated[Name, Descriptor(root=bpy.types.ColorManagedInputColorspaceSettings, prop=bpy.types.ColorManagedInputColorspaceSettings.bl_rna.properties["name"])]
type _Origin = str | DisplayView

# --- [CONSTANTS] ------------------------------------------------------------------------

CONFIGURED: Final = Setting(
    descriptor=Descriptor(root=bpy.types.BlendData, owner=("colorspace",), prop=bpy.types.BlendFileColorspace.bl_rna.properties["is_missing_opencolorio_config"]), accepted=(False,)
)
EXPOSURE: Final = Descriptor.of(bpy.types.ColorManagedViewSettings, ("exposure",), bpy.types.FloatProperty).prop
NO_LOOK: Final[str] = "None"
_TINT_PER_DUV: Final = 3000.0

# --- [MODELS] ---------------------------------------------------------------------------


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
    emulation: str | msgspec.UnsetType = msgspec.UNSET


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
    """Display and view settings of one color-managed owner: a scene, a display node, or an overriding image format."""

    display_settings: DisplaySettings = DisplaySettings()
    view_settings: ViewSettings = ViewSettings()

    @classmethod
    def of(cls, view: DisplayView) -> "ColorManagement":
        """Returns the settings a view forms through, the host's look `NO_LOOK` as disabled."""
        return cls(
            display_settings=DisplaySettings(display_device=view.display),
            view_settings=ViewSettings(view_transform=view.view, look=NO_LOOK if view.looks_override is None else view.looks_override, exposure=view.exposure, gamma=view.gamma),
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
    """Application OCIO rows and views installed over Blender's bundled configuration, keeping the view transforms an earlier installation added and the folder content the first installation replaced, which the restore command puts back."""

    build: ConfigBuild = msgspec.field(default_factory=ConfigBuild)
    views: tuple[ConfigView, ...] = ()

    @property
    def folder(self) -> Path:
        """User configuration folder Blender reads on start in place of its bundled one."""
        return Path(bpy.utils.user_resource("DATAFILES", path="colormanagement"))

    @property
    def merged(self) -> Outcome[tuple[PyOpenColorIO.Config, ConfigBuild]]:
        """Bundled base configuration, independent of a user installation, and the application build with the views' view transforms and the earlier installation's added."""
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
        """Installs the complete configuration Blender reads on restart, keeping under the extension ID the folder content the first installation replaced."""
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
        """Restores the folder content the first installation replaced, removing the folder where it held none, absent fault for a folder no installation of the extension wrote."""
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


class HdrWindow(Condition, frozen=True, kw_only=True):
    """Window showing HDR color while the context scene's preview forms an HDR frame, PQ alone under `absolute`."""

    absolute: bool = False

    def formed(self, context: bpy.types.Context) -> bool:
        """Whether the context scene's preview, its display formation or else the scene view of a color encoding, forms the frame into an HDR display space, absolute PQ under `absolute`."""
        config = PyOpenColorIO.GetCurrentConfig()
        source: Option[_Origin] = _linear(config)
        return (
            option
            .of_optional(context.scene)
            .bind(
                lambda scene: (
                    flow(config, (entry for entry in scene.compositor_effects if entry.enable_for_preview), source)
                    .default_value(source)
                    .bind(lambda origin: Some(origin) if isinstance(origin, DisplayView) else Some(viewed(scene)).filter(lambda _: not config.getColorSpace(origin).isData()))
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

# --- [COLORS]


def white_of(temperature: float, tint: float) -> WhitePoint:
    """Returns white of a Blender temperature and tint, the tint `TINT_PER_DUV` per unit Duv."""
    return WhitePoint(temperature=temperature, duv=tint / _TINT_PER_DUV)


def tint_of(white: WhitePoint) -> float:
    """Returns the Blender tint of `white`."""
    return white.duv * _TINT_PER_DUV


# --- [VIEWS]


def viewed(holder: bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay | bpy.types.ImageFormatSettings) -> DisplayView:
    """Reads an owner's OCIO display, view, look, exposure, and gamma, the host's look `NO_LOOK` as disabled."""
    match holder:
        case bpy.types.bpy_struct(
            view_settings=bpy.types.ColorManagedViewSettings(view_transform=view, look=look, exposure=exposure, gamma=gamma),
            display_settings=bpy.types.ColorManagedDisplaySettings(display_device=display),
        ):
            return DisplayView(display=display, view=view, looks_override=None if look == NO_LOOK else look, exposure=exposure, gamma=gamma)
        case _:
            raise TypeError(holder)


def displayed(scene: bpy.types.Scene, view: DisplayView) -> Outcome[None]:
    """Writes a view to the scene in host order, outputs overriding color management keeping their own."""
    return assigned(scene, member_paths(ColorManagement.of(view).members()))


def followed(scene: bpy.types.Scene, nodes: Iterable[bpy.types.CompositorNodeConvertToDisplay]) -> Outcome[tuple[tuple[bpy.types.CompositorNodeConvertToDisplay, DisplayView], ...]]:
    """Writes the scene display device to each display node showing another, returning each written node with the view Blender matched to the device."""
    display = viewed(scene).display
    return accumulated(written(node, ("display_settings", "display_device"), display).map(lambda _: (node, viewed(node))) for node in nodes if viewed(node).display != display)


def entering_space(config: PyOpenColorIO.Config, entry: bpy.types.SceneCompositorEffect, identifier: str) -> Option[str]:
    """Returns a native entry input's encoding, Nothing for an unknown source."""
    source: Option[_Origin] = _linear(config)
    first = option.of_optional(entry.node_group).map(lambda tree: next((socket.identifier for socket in interface_sockets(tree)), None)).to_optional()
    return (
        id_data(bpy.types.Scene, entry)
        .bind(lambda scene: flow(config, (prior for prior in takewhile(lambda prior: prior != entry, scene.compositor_effects) if prior.enable_for_preview), source))
        .default_value(NOTHING)
        if identifier == first
        else source
    ).bind(lambda origin: _space(config, origin))


# --- [TRACES]


def _space(config: PyOpenColorIO.Config, origin: _Origin) -> Option[str]:
    """Resolves a display formation to its native output colorspace."""
    return origin.colorspace(config).map(lambda found: found.getName()) if isinstance(origin, DisplayView) else Some(origin)


def _linear(config: PyOpenColorIO.Config) -> Option[str]:
    """Resolves the native scene-linear role, absent for a configuration without it."""
    return option.of_optional(config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR)).map(lambda space: space.getName())


def _traced(config: PyOpenColorIO.Config, tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, entering: Callable[[str], Option[_Origin]]) -> Option[_Origin]:
    """Resolves agreeing color origins over reachable links and group instances, unknown for cycles or mixed encodings."""
    linear: Option[_Origin] = _linear(config)
    parents: list[tuple[bpy.types.CompositorNodeGroup, bpy.types.NodeTree, int | None]] = []
    instances: dict[tuple[bpy.types.CompositorNodeGroup, int | None], int] = {}

    @cache
    def linked(owner: bpy.types.NodeTree) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
        return feeds((owner,))

    def sources(inlet: bpy.types.NodeSocket, context: int | None) -> tuple[Option[_Origin], Iterable[tuple[bpy.types.NodeSocket, int | None]]]:
        fed = linked(tree if context is None else parents[context][1])
        match inlet.is_output, inlet.node, context:
            case False, _, _:
                return linear, ((outlet, context) for _, outlet in fed.get(inlet, ()))
            case _, bpy.types.Node(mute=True) as node, _:
                source = next((link.from_socket for link in node.internal_links if link.to_socket == inlet), None)
                return linear, ((source, context),) if source is not None else ()
            case _, bpy.types.NodeGroupInput(), None:
                return entering(inlet.identifier), ()
            case _, bpy.types.NodeGroupInput(), int(enclosing_group):
                parent, _, enclosing = parents[enclosing_group]
                source = socket_at(parent.inputs, inlet.identifier).to_option().to_optional()
                return NOTHING, ((source, enclosing),) if source is not None else ()
            case _, bpy.types.CompositorNodeConvertToDisplay(inputs=bpy.types.bpy_prop_collection() as inputs) as display, _:
                invert = inputs["Invert"]
                return (NOTHING if invert in fed else linear if invert.default_value else Some(viewed(display))), ()
            case _, bpy.types.CompositorNodeConvertColorSpace(to_color_space=name), _:
                return option.of_optional(config.getColorSpace(name)).map(lambda found: found.getName()), ()
            case _, bpy.types.CompositorNodeImage(image=bpy.types.Image(colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=True, name=name))), _:
                return Some(name), ()
            case _, bpy.types.CompositorNodeGroup(node_tree=bpy.types.NodeTree(is_missing=False) as inner) as node, _:
                instance = instances.setdefault((node, context), len(parents))
                match instance:
                    case index if index == len(parents):
                        parents.append((node, inner, context))
                    case _:
                        pass
                source = active_output(inner).bind(lambda output: socket_at(output.inputs, inlet.identifier)).to_option().to_optional()
                return linear, ((source, instance),) if source is not None else ()
            case _, bpy.types.Node() as node, _:
                return linear, ((held, context) for held in node.inputs if isinstance(held, bpy.types.NodeSocketColor))
            case _:
                return linear, ()

    root: tuple[bpy.types.NodeSocket, int | None] = socket, None
    pending: list[tuple[tuple[bpy.types.NodeSocket, int | None], Iterator[tuple[bpy.types.NodeSocket, int | None]], Option[_Origin], Option[Option[_Origin]]]] = []
    active: set[tuple[bpy.types.NodeSocket, int | None]] = set()
    completed: dict[tuple[bpy.types.NodeSocket, int | None], Option[_Origin]] = {}
    answer: Option[Option[_Origin]] = NOTHING

    def asked(state: tuple[bpy.types.NodeSocket, int | None]) -> None:
        fallback, children = sources(*state)
        pending.append((state, iter(children), fallback, NOTHING))
        active.add(state)

    def stepped() -> bool:
        nonlocal answer
        state, children, fallback, prior = pending[-1]
        disagrees = prior.is_some() and answer.is_some() and prior != answer
        agreed = prior.or_else(answer)
        match None if disagrees else next(children, None):
            case None:
                value = NOTHING if disagrees else agreed.default_value(fallback)
                completed[state] = value
                active.remove(state)
                pending.pop()
                answer = Some(value)
            case child:
                pending[-1] = state, children, fallback, agreed
                match completed.get(child):
                    case None if child in active:
                        answer = Some(NOTHING)
                    case None:
                        answer = NOTHING
                        asked(child)
                    case origin:
                        answer = Some(origin)
        return bool(pending)

    asked(root)
    deque(iter(stepped, False), maxlen=0)
    return completed[root]


def traced(config: PyOpenColorIO.Config, tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, entering: Callable[[str], Option[str]]) -> Option[str]:
    """Returns the colorspace reaching an input socket through effective links and native mute connections.

    Args:
        config: OCIO config naming each space.
        tree: Tree holding the socket.
        socket: Input socket the value reaches.
        entering: Space of the value at each group input socket identifier of `tree`.

    Returns:
        Space a display or colorspace conversion writes, a data image holds, or a group input receives, scene linear for socket defaults,
        Nothing for an unknown output colorspace.
    """
    return _traced(config, tree, socket, entering).bind(lambda origin: _space(config, origin))


def flow(config: PyOpenColorIO.Config, entries: Iterable[bpy.types.SceneCompositorEffect], entering: Option[_Origin]) -> Option[Option[_Origin]]:
    """Propagates encoding until native output eligibility stops the effect stack."""

    def exited(entry: bpy.types.SceneCompositorEffect, entering: Option[_Origin]) -> Option[Option[_Origin]]:
        match entry.node_group:
            case None | bpy.types.NodeTree(is_missing=True):
                return Some(entering)
            case tree if isinstance(socket := next(interface_sockets(tree, "OUTPUT"), None), bpy.types.NodeTreeInterfaceSocketColor):
                first = next((item.identifier for item in interface_sockets(tree)), None)
                linear: Option[_Origin] = _linear(config)
                return Some(
                    active_output(tree)
                    .to_option()
                    .map(lambda output: _traced(config, tree, output.inputs[socket.identifier], lambda identifier: entering if identifier == first else linear))
                    .default_value(linear)
                )
            case _:
                return NOTHING

    return reduce(lambda held, entry: held.bind(lambda origin: exited(entry, origin)), entries, Some(entering))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CONFIGURED",
    "EXPOSURE",
    "NO_LOOK",
    "ColorManagement",
    "ColorSpace",
    "ConfigInstall",
    "ConfigView",
    "DisplaySettings",
    "HdrWindow",
    "Settings",
    "ViewSettings",
    "displayed",
    "entering_space",
    "flow",
    "followed",
    "tint_of",
    "traced",
    "viewed",
    "white_of",
]
