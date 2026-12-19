"""Scene output grammar, Blender 5.4 project variables and native template spelling, takes, the output folder, and planned text edits of File Output and frame node strings."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
import datetime
from functools import partial
from itertools import chain, count
import math
import ntpath
import os
from pathlib import Path
import posixpath
import re
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import Error, identity, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.stores import existing, removed
from rasm.rendering.outputs import Field, Fields, NumberField, NumberKey, Output, OutputName, stepped, TextField, TextKey

from ...commands.invocations import Suppressible
from ...commands.native import called
from ...commands.operators import Answer, Call, Done, Empty, Operator, tallied, Unchanged
from ...data.ids.references import Handle
from ...data.lifecycle.events import located, runtime
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, FileHandlerHook, Registrable, Subscription
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.paths import rna_definition, rooted
from ...data.rna.properties import Changed
from ...data.rna.snapshots import assigned, SNAPSHOT_DECODER
from ...errors import HostReason
from ...files.sessions import BlendFile
from ...scene.cameras import render_views
from ...settings.attachments import Attached, Attachment
from ...settings.presets import Preset
from ...settings.storage import Stored
from ...ui.layout.rows import OperatorButton
from ...ui.layout.sections import Section
from ...ui.layout.stores import Store
from .formats import extension

# --- [CONSTANTS] ------------------------------------------------------------------------

NATIVE: Final = MappingProxyType({TextKey.SCENE: "scene_name", TextKey.CAMERA: "camera_name", TextKey.FILE: "blend_name"})
PROJECT_ROOT: Final = "project_root"
CAPACITY: Final = Descriptor.of(bpy.types.RenderSettings, ("filepath",), bpy.types.StringProperty).prop.length_max
IMAGE_EXTENSIONS: Final[frozenset[str]] = frozenset(bpy.path.__dict__.get("extensions_image", ()))
EDITED: Final = Setting(
    descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, prop=bpy.types.SpaceNodeEditor.bl_rna.properties["tree_type"]), accepted=(bpy.types.CompositorNodeTree.__name__,)
) & Setting(descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, owner=("edit_tree",), prop=bpy.types.ID.bl_rna.properties["is_editable"]))

# --- [MODELS] ---------------------------------------------------------------------------


class Outputs(bpy.types.PropertyGroup):
    """Scene output template, source-file grammar, take, and project-variable root."""

    template: Annotated[str, bpy.props.StringProperty(name="Template", description="Written file path under output folder", default="{file}/v{version:3}/{layer}/{pass}/{frame:4}")]
    stem: Annotated[str, bpy.props.StringProperty(name="File Name Grammar", description="Project, shot, and take grammar of blend file name", default="{project}_{shot}")]
    version: Annotated[int, bpy.props.IntProperty(name="Version", description="Take when file name holds none", min=1, default=1)]
    use_variable: Annotated[bool, bpy.props.BoolProperty(name="Project Variable", description="Root outputs under a project path variable, preferences output folder when off")]
    variable: Annotated[str, bpy.props.StringProperty(name="Variable", description="Project path variable", default="renders")]


class Replace(bpy.types.PropertyGroup):
    """Pattern, replacement text, regex mode, and case sensitivity."""

    find: Annotated[str, bpy.props.StringProperty(name="Find", description="Text to find in selected paths, labels, and item names")]
    replace: Annotated[str, bpy.props.StringProperty(name="Replace", description=r"Replacement, regex groups as \1 or \g<name>")]
    regex: Annotated[bool, bpy.props.BoolProperty(name="Regular Expression", description="Read Find as a Python regular expression")]
    case: Annotated[bool, bpy.props.BoolProperty(name="Match Case", description="Match upper and lower case as written")]


class Bump(bpy.types.PropertyGroup):
    """Version-token offset."""

    offset: Annotated[int, bpy.props.IntProperty(name="Offset", description="Versions each token moves by", default=1)]


class Rename(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Native string owner with its original and requested text."""

    node: bpy.types.Node
    owner: bpy.types.Node | bpy.types.NodeCompositorFileOutputItem
    prop: bpy.types.StringProperty
    before: str
    requested: str


class NodePaths(msgspec.Struct, frozen=True, kw_only=True):
    """Path member values and requested File Output item names."""

    members: Mapping[Descriptor, str]
    items: tuple[str, ...]


class OutputPath(msgspec.Struct, frozen=True, kw_only=True):
    """Composed scene output request with literal and native-template spellings."""

    name: OutputName
    root: str
    base: Path
    fields: Fields
    orders: Mapping[str, int]
    spelled: frozenset[TextKey] = frozenset(NATIVE)

    @property
    def copied(self) -> Self:
        """Job-copy path spelling source folder and file name literally."""
        return msgspec.structs.replace(self, root=os.fsdecode(bpy.path.template_escape(self.base.as_posix())), spelled=self.spelled - {TextKey.FILE})

    def rerooted(self, base: Path) -> Self:
        """Returns the output request under a different directory."""
        return msgspec.structs.replace(self, base=base, root=os.fsdecode(bpy.path.template_escape(base.as_posix())))

    def spelling(self, part: Field) -> Option[str]:
        """Returns native variables for selected words and frame padding."""
        match part:
            case TextField(key=key):
                return option.of_optional(NATIVE.get(key)).filter(lambda _: key in self.spelled).map(lambda name: f"{{{name}}}")
            case NumberField(key=NumberKey.FRAME, width=width):
                return Some("#" * width)
            case NumberField():
                return NOTHING

    @classmethod
    def of(cls, outputs: Outputs, scene: bpy.types.Scene, root: tuple[str, Path], blend: Option[Path], day: datetime.date) -> Outcome[Self]:
        """Combines template and stem grammars with source-file fields."""
        native, base = root

        def built(name: OutputName, stem: OutputName) -> Outcome[Self]:
            shared = name.keys & stem.keys
            words, counted = shared - frozenset(NumberKey), NumberKey.VERSION in shared
            parsed = blend.to_result_with(lambda: Fault.of(HostReason.REQUIRED, Pathed.unsaved.message)).bind(lambda path: stem.parse(path.stem)) if words or counted else Ok(Fields())
            host = (
                {TextKey.SCENE: scene.name, TextKey.DATE: day.isoformat()}
                | dict(option.of_optional(scene.camera).map(lambda camera: (TextKey.CAMERA, camera.name)).to_list())
                | {TextKey.FILE: blend.map(lambda path: path.stem).default_with(lambda: bpy.app.translations.pgettext_data("Unsaved"))}
            )
            return parsed.map(
                lambda found: cls(
                    name=name,
                    root=native,
                    base=base,
                    fields=Fields(
                        texts=host | {key: value for key, value in found.texts.items() if key in words}, numbers={NumberKey.VERSION: found.numbers[NumberKey.VERSION] if counted else outputs.version}
                    ),
                    orders={layer.name: position for position, layer in enumerate(scene.view_layers, 1)},
                )
            )

        return joined(built, OutputName.of(outputs.template), OutputName.of(outputs.stem))

    def filled_fields(self, layer: str, output: Output, item: Option[str]) -> Fields:
        """Returns fields populated for `layer`, `output`, and optional `item`."""
        return Fields(
            texts={**self.fields.texts, TextKey.LAYER: layer, TextKey.OUTPUT: output, TextKey.PASS: item.default_value(output)},
            numbers={**self.fields.numbers, **dict(option.of_optional(self.orders.get(layer)).map(lambda order: (NumberKey.ORDER, order)).to_list())},
        )

    def text(self, layer: str, output: Output, item: Option[str] = NOTHING) -> Outcome[str]:
        """Composes a relative native template with literal field values."""
        filled = self.filled_fields(layer, output, item)
        return self.name.compose(msgspec.structs.replace(filled, texts={key: os.fsdecode(bpy.path.template_escape(value)) for key, value in filled.texts.items()}), self.spelling)

    def scene_output(self, scene: bpy.types.Scene, *, layer: Option[bpy.types.ViewLayer] = NOTHING) -> Outcome[str]:
        """Composes the requested layer's preview path, resolving native target-scene context when none was requested."""
        with bpy.context.temp_override(scene=scene):
            return (
                layer.map(Ok).default_with(lambda: rooted(bpy.types.ViewLayer, bpy.context)).bind(lambda held: self.text(held.name, Output.PREVIEW)).map(lambda text: posixpath.join(self.root, text))
            )

    def literal(self, layer: str, output: Output, item: Option[str], frame: int, *, suffix: Option[str] = NOTHING) -> Outcome[Path]:
        """Composes a frame's literal filename and suffix under its output root."""
        fields = self.filled_fields(layer, output, item)
        return self.name.path(self.base, msgspec.structs.replace(fields, numbers={**fields.numbers, NumberKey.FRAME: frame}), suffix=suffix.default_value(""))

    def next_version(self, scene: bpy.types.Scene) -> int:
        """Returns next take after matching files, ignoring date."""
        held = self.name.keys - {TextKey.DATE}
        fields = Fields(texts={key: value for key, value in self.fields.texts.items() if key in held})
        return self.name.next_version(self.base, fields, stem_suffixes=tuple(view.file_suffix for view in render_views(scene.render)))

    def removed(self, scene: bpy.types.Scene, frames: range) -> Outcome[None]:
        """Removes scene outputs under job root."""

        def dropped(frame: int, view: Option[bpy.types.SceneRenderView]) -> Outcome[None]:
            return frame_file(scene.render, frame, view=view).bind(lambda file: removed(file).map(lambda _: None) if bpy.path.is_subdir(str(file), str(self.base)) else Ok(None))

        views = frame_views(scene.render)
        return accumulated(dropped(frame, view) for frame in frames for view in views).map(lambda _: None)


class Pathed(msgspec.Struct, frozen=True, kw_only=True):
    """Bound scene output settings and shared native descriptors."""

    filepath: ClassVar[Descriptor] = Descriptor(root=bpy.types.RenderSettings, prop=bpy.types.RenderSettings.bl_rna.properties["filepath"])
    directory: ClassVar[Descriptor] = Descriptor(root=bpy.types.CompositorNodeOutputFile, prop=bpy.types.CompositorNodeOutputFile.bl_rna.properties["directory"])
    file_name: ClassVar[Descriptor] = Descriptor(root=bpy.types.CompositorNodeOutputFile, prop=bpy.types.CompositorNodeOutputFile.bl_rna.properties["file_name"])
    unsaved: ClassVar[Condition] = ~Setting(descriptor=Descriptor(root=bpy.types.Context, owner=("blend_data",), prop=bpy.types.BlendData.bl_rna.properties["filepath"]), accepted=("",))
    attached: Attached[Outputs]
    stored: Stored[OutputPath]

    def path(self, scene: bpy.types.Scene, day: datetime.date, saving: Option[Path] = NOTHING) -> Outcome[OutputPath]:
        """Returns stored render path, else composes scene settings at day for the file being saved or the session file."""
        blend = saving.or_else_with(lambda: BlendFile.read().path)

        def resolved(native: str, folder: str) -> Outcome[tuple[str, Path]]:
            base = Path(bpy.path.abspath(folder, start=blend.map(lambda file: str(file.parent)).to_optional()))
            return Ok((native, base)) if base.is_absolute() else Error(Fault.of(HostReason.REQUIRED, f"saved file or absolute output folder, {folder} resolving against the working directory"))

        def root(outputs: Outputs) -> Outcome[tuple[str, Path]]:
            def directory(project: bpy.types.BlenderProject) -> Option[str]:
                return (
                    Some(project.root_path)
                    if outputs.variable == PROJECT_ROOT
                    else next(
                        (
                            Some(item.value)
                            for item in project.variables
                            if item.name == outputs.variable
                            and (isinstance(item, bpy.types.ProjectVariableFilepath) or (isinstance(item, bpy.types.ProjectVariableString) and item.subtype == "FILEPATH"))
                        ),
                        NOTHING,
                    )
                )

            return (
                option
                .of_optional(bpy.data.project)
                .bind(directory)
                .map(lambda folder: resolved(f"{{{outputs.variable}}}", folder))
                .default_with(lambda: Error(Fault.of(Reason.ABSENT, "Blender project path variable", member=outputs.variable)))
                if outputs.use_variable
                else rooted(bpy.types.Preferences, bpy.context)
                .map(lambda preferences: preferences.filepaths.render_output_directory)
                .bind(lambda folder: resolved(os.fsdecode(bpy.path.template_escape(folder)), folder))
            )

        outputs = self.attached.struct(scene)
        return self.stored.read(scene).bind(lambda held: held.map(Ok).default_with(lambda: root(outputs).bind(lambda found: OutputPath.of(outputs, scene, found, blend, day))))

    def node(self, path: OutputPath, layer: str, output: Output, passes: tuple[str, ...], *, layered: bool) -> Outcome[NodePaths]:
        """Builds node members and requested item names for one multilayer file or a file per item."""
        return (
            path.text(layer, output).map(
                lambda text: NodePaths(members={self.directory: path.root, self.file_name: text}, items=passes if TextKey.LAYER in path.name.keys else tuple(f"{layer}.{name}" for name in passes))
            )
            if layered
            else accumulated(path.text(layer, output, Some(name)) for name in passes).map(lambda texts: NodePaths(members={self.directory: path.root, self.file_name: ""}, items=texts))
        )

    def recomposed(self, scene: bpy.types.Scene, day: datetime.date, saving: Option[Path] = NOTHING) -> Outcome[None]:
        """Writes scene output at `day` when native value differs."""
        return self.path(scene, day, saving).bind(lambda path: path.scene_output(scene)).bind(lambda text: self.filepath.write(scene.render, text)).map(lambda _: None)

    def placed(self, scene: bpy.types.Scene, path: OutputPath) -> Outcome[OutputPath]:
        """Stores the path and writes it to the scene's render settings."""
        return self.stored.write(scene, path).bind(lambda _: path.scene_output(scene)).bind(lambda text: self.filepath.write(scene.render, text)).map(lambda _: path)

    def refreshed(self, identity: Identity, day: datetime.date, saving: Option[Path] = NOTHING) -> Outcome[None]:
        """Recomposes stored scenes at `day` except owned runtime scenes."""
        return accumulated(self.recomposed(scene, day, saving) for scene in bpy.data.scenes if self.attached.stored(scene) and not runtime(identity, scene)).map(lambda _: None)

    def took(self, scene: bpy.types.Scene, day: datetime.date) -> Outcome[int]:
        """Writes next take from one settings snapshot."""

        def wrote(path: OutputPath) -> Outcome[int]:
            version = path.next_version(scene)
            return assigned(self.attached.struct(scene), {("version",): version}).map(lambda _: version)

        return self.path(scene, day).bind(wrote)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PATHS]


def today() -> datetime.date:
    """Returns the local calendar date an entry point composes output paths at, read once per entry."""
    return datetime.datetime.now(datetime.UTC).astimezone().date()


def frame_views(render: bpy.types.RenderSettings, *, individual: bool | None = None) -> tuple[Option[bpy.types.SceneRenderView], ...]:
    """Returns one entry per independently written view, or one entry for a shared file."""
    split = render.image_settings.views_format == "INDIVIDUAL" if individual is None else individual
    return tuple(map(Some, render_views(render))) if render.use_multiview and split else (NOTHING,)


def frame_file(render: bpy.types.RenderSettings, frame: int, *, preview: bool = False, view: Option[bpy.types.SceneRenderView] = NOTHING) -> Outcome[Path]:
    """Returns the native animation file path via `RenderSettings.frame_path`, with templates, frame, preview, and camera-view suffix resolved."""
    return (
        catch(render.frame_path, exception=RuntimeError)(frame=frame, preview=preview, view=view.map(lambda held: held.name).default_value(""))
        .map(Path)
        .map_error(partial(Fault.of, HostReason.REFUSED, render))
    )


def path_bytes(text: str, reserve: int = 0) -> str:
    """Copies a native path buffer, retaining filesystem bytes at its RNA capacity."""
    return text.encode(errors="surrogateescape")[: CAPACITY - 1 - reserve].decode(errors="surrogateescape")


def path_frame(text: str, frame: int, digits: int) -> str:
    """Expands the last basename hash group, appending requested frame digits when absent."""
    name = ntpath.basename(text)
    found = re.search(r"#+(?=[^#]*$)", name)
    width = len(found[0]) if found else digits
    start = len(text) - len(name) + found.start() if found else len(text)
    end = start + width if found else start
    return path_bytes(f"{text[:start]}{'-' if frame < 0 else ''}{abs(frame):0{width}d}{text[end:]}") if width else text


def path_suffix(text: str, suffix: str) -> str:
    """Inserts a native suffix before an existing extension when its path buffer holds it."""
    stem, previous = ntpath.splitext(text)
    return f"{stem}{suffix}{previous}" if len(text.encode(errors="surrogateescape")) + len(suffix.encode()) < CAPACITY else text


def view_path(scene: bpy.types.Scene, text: str, view: Option[bpy.types.SceneRenderView]) -> str:
    """Adds the requested native view suffix while scene multiview is enabled."""
    return path_suffix(text, view.map(lambda held: held.file_suffix).default_value("") if scene.render.use_multiview else "")


def sanitize_filename(value: str) -> str:
    """Sanitizes a template variable value for safe inclusion in a filename."""
    safe = re.sub(r'[\x01-\x1f/\\?*:|"<>]', "_", path_bytes(value))
    safe = f"_{safe[1:]}" if safe and not safe.strip(".") else safe
    reserved = os.name == "nt" and re.match(r"(?:con|prn|aux|null|com[1-9]|lpt[1-9])(?:\.|$)", safe, re.IGNORECASE | re.ASCII) is not None
    safe = f"{safe[:-1]}_" if os.name == "nt" and safe.endswith(".") else safe
    return f"_{safe[1:]}" if reserved else safe


def project_variable_value(variable: bpy.types.ProjectVariable) -> Option[str | int | float]:
    """Reads project template values with their native numeric types and pathname policy."""
    match variable:
        case bpy.types.ProjectVariableFilepath(value=value):
            return Some(path_bytes(value))
        case bpy.types.ProjectVariableString(subtype="FILEPATH", value=value):
            return Some(path_bytes(value))
        case bpy.types.ProjectVariableString(value=value):
            return Some(sanitize_filename(value))
        case bpy.types.ProjectVariableInteger(value=number):
            return Some(number)
        case bpy.types.ProjectVariableFloat(value=decimal):
            return Some(decimal)
        case _:
            return NOTHING


def template_value(held: str | float, specifier: str | None, /) -> str:
    """Renders native hash padding and decimal precision with Python's numeric formatting."""
    match held, specifier, re.fullmatch(r"(#+)?(?:\.(#+))?", specifier or ""):
        case _, None, _:
            return str(held)
        case int() | float(), text, re.Match() as spec if text:
            whole, fraction = map(len, spec.groups(""))
            match held, fraction:
                case int(), 0:
                    return f"{held:0{whole}d}"
                case int(), digits:
                    return f"{held:0{whole}d}.{'0' * digits}"
                case float(), 0:
                    decimal, integer = math.modf(held)
                    rounded = int(integer) + ((-1 if held < 0 else 1) if abs(decimal) >= 0.5 else 0)
                    return f"{rounded:0{whole}d}"
                case _, digits:
                    width = whole + digits + 1 if whole else 0
                    return f"{held:0{width}.{digits}f}"
        case _:
            raise ValueError(f"Invalid format specifier {specifier!r} for {held!r}")


def image_path(
    scene: bpy.types.Scene,
    base: str,
    extension: str,
    view: Option[bpy.types.SceneRenderView],
    *,
    use_extension: bool,
    framed: Callable[[str], str] = identity,
    node: bpy.types.CompositorNodeOutputFile | None = None,
) -> Outcome[str]:
    """Resolves Blender 5.4 project variables, native templates, frame padding, suffixes, and extensions.

    Args:
        scene: Scene supplying native `{scene_name}`, `{camera_name}`, and multiview suffixes.
        base: Raw template path before variable expansion.
        extension: Still image file extension including leading dot.
        view: Optional camera view for multiview suffixing.
        use_extension: Whether to enforce `extension`.
        framed: Frame-number expansion phase.
        node: Native File Output node, which owns the node and library template values.

    Returns:
        Native path text, or faults for unknown variables or invalid template syntax.
    """
    project = option.of_optional(bpy.data.project)
    render = scene.render
    owner = (node.id_data or scene) if node is not None else scene
    global_file = bpy.data.filepath
    library = owner.library
    library_file = bpy.path.abspath(library.filepath, library=library.parent) if library is not None else global_file
    variables: dict[str, str | int | float] = {
        NATIVE[TextKey.SCENE]: sanitize_filename(scene.name),
        **dict(option.of_optional(scene.camera).map(lambda camera: (NATIVE[TextKey.CAMERA], sanitize_filename(camera.name))).to_list()),
        **{
            key: path_bytes(ntpath.splitext(ntpath.basename(file))[0] if file else bpy.app.translations.pgettext_data("Unsaved"))
            for key, file in ((NATIVE[TextKey.FILE], global_file), ("blend_name_lib", library_file))
        },
        "blend_dir": path_bytes(f"{Path(global_file).parent}{os.sep}" if global_file else "./"),
        "blend_dir_lib": path_bytes(f"{Path(library_file).parent}{os.sep}" if library_file else "./"),
        "resolution_x": render.resolution_x * render.resolution_percentage // 100,
        "resolution_y": render.resolution_y * render.resolution_percentage // 100,
        "fps": render.fps / render.fps_base,
        **({"node_name": sanitize_filename(node.name)} if node is not None else {}),
        **{variable.name: resolved_value for current in project.to_list() for variable in reversed(tuple(current.variables)) for resolved_value in project_variable_value(variable).to_list()},
        **project.map(lambda current: {PROJECT_ROOT: path_bytes(current.root_path), "project_name": sanitize_filename(current.name)}).default_value({}),
    }

    def replaced(token: re.Match[str]) -> str:
        match token[0]:
            case "{{" | "}}":
                return token[0][0]
            case "{" | "}":
                raise ValueError(f"Unbalanced template brace at position {token.start()}")
            case _:
                return template_value(variables[token[1]], token[2])

    def resolved() -> str:
        expanded = path_bytes(re.sub(r"\{\{|\}\}|\{([^{}:]*)(?::([^{}]*))?\}|[{}]", replaced, path_bytes(base, 10)))
        mounted = f"/{expanded[0].lower()}{expanded[2:]}" if os.name != "nt" and re.match(r"[A-Za-z]:[/\\]", expanded) else expanded
        prefix = 4 if mounted.startswith("\\\\?\\") else 2 if mounted.startswith("\\\\") else 0
        slashed = mounted[:prefix] + mounted[prefix:].replace("\\", "/")
        absolute = path_bytes(f"{bpy.path.abspath('//')}{slashed[2:]}" if slashed.startswith("//") else bpy.path.abspath(slashed))
        separator = (os.sep, os.altsep or os.sep)
        dot = absolute.endswith(f"{os.sep}.")
        normalized = os.path.normpath(absolute[:-1] if dot else absolute) if absolute else absolute
        directory = absolute.endswith(separator) or (absolute.endswith(f"{os.sep}..") and ntpath.basename(normalized) not in {".", ".."})
        joined = f"{normalized}{os.sep}" if (dot or directory) and not normalized.endswith(os.sep) else normalized
        numbered = framed(f"{joined}." if dot else joined)
        named = path_suffix(numbered, bpy.app.translations.pgettext_data("Untitled")) if numbered.endswith(separator) else numbered
        written = view_path(scene, named, view)
        prior = ntpath.splitext(written)[1].lower()
        accepted = {".jpg": {".jpg", ".jpeg"}, ".tif": {".tif", ".tiff"}}.get(extension, {extension})
        match use_extension and prior not in accepted:
            case False:
                return written
            case True:
                stem, suffix = ntpath.splitext(written)
                known = suffix.lower() in IMAGE_EXTENSIONS
                target = stem if known else written.rstrip(".")
                return f"{target}{extension}" if len(target.encode(errors="surrogateescape")) + len(extension.encode()) < CAPACITY else written if known else target

    try:
        return Ok(resolved())
    except (KeyError, OverflowError, ValueError) as error:
        return Error(Fault.of(Reason.INVALID, base, error))


def file_output_path(
    scene: bpy.types.Scene,
    node: bpy.types.CompositorNodeOutputFile,
    settings: bpy.types.ImageFormatSettings,
    frame: int,
    *,
    animation: Option[bool],
    item: Option[bpy.types.NodeCompositorFileOutputItem] = NOTHING,
    view: Option[bpy.types.SceneRenderView] = NOTHING,
) -> Outcome[Path]:
    """Resolves an owned File Output's live strings, actual item name, format and render mode."""
    base = path_bytes(f"{node.directory}{'' if node.directory.endswith((os.sep, os.altsep or os.sep)) else os.sep}{node.file_name}{item.map(lambda held: held.name).default_value('')}")

    def chosen(paths: tuple[Path, ...]) -> Outcome[Path]:
        match tuple(dict.fromkeys(paths)):
            case (path,):
                return Ok(path)
            case candidates:
                return Error(Fault.of(Reason.UNMET, node, candidates, member="render mode for distinct still and animation paths"))

    return (
        extension(settings)
        .to_result_with(lambda: Fault.of(Reason.OUTSIDE, settings, settings.file_format, member="still image extension"))
        .bind(
            lambda suffix: accumulated(
                image_path(
                    scene,
                    base if animated else path_frame(base, frame, 0),
                    suffix,
                    view,
                    use_extension=node.use_file_extension,
                    framed=partial(path_frame, frame=frame, digits=4) if animated else identity,
                    node=node,
                ).map(Path)
                for animated in animation.map(lambda mode: (mode,)).default_with(lambda: (False, True))
            )
        )
        .bind(chosen)
    )


# --- [RENAMES]


def planned_edits(node: bpy.types.CompositorNodeOutputFile | bpy.types.NodeFrame, transform: Callable[[str], Outcome[Option[str]]]) -> Outcome[tuple[Rename, ...]]:
    """Plans original requests for native node strings and File Output item names."""
    texts = tuple(prop for prop in rna_definition(node).properties if isinstance(prop, bpy.types.StringProperty) and (prop.is_path_supports_templates or prop.identifier == "label"))
    items = tuple(
        (item, prop) for item in (node.file_output_items if isinstance(node, bpy.types.CompositorNodeOutputFile) else ()) for prop in option.of_optional(rna_definition(item).name_property).to_list()
    )
    return accumulated(
        transform(before).map(lambda changed: tuple(Rename(node=node, owner=owner, prop=prop, before=before, requested=request) for request in changed.to_list()))
        for owner, prop in (*((node, prop) for prop in texts), *items)
        for before in (getattr(owner, prop.identifier),)
    ).map(lambda groups: tuple(chain.from_iterable(groups)))


def planned_replacements(nodes: Iterable[bpy.types.Node], properties: Replace) -> Outcome[tuple[Rename, ...]]:
    """Plans every string edit before writes."""
    replacement = properties.replace

    insert: Callable[[re.Match[str]], str] = (lambda found: found.expand(replacement)) if properties.regex else (lambda _: replacement)

    def substituted(pattern: re.Pattern[str], text: str) -> Outcome[Option[str]]:
        try:
            changed = pattern.sub(insert, text)
        except (IndexError, re.PatternError) as error:
            return Error(Fault.of(Reason.INVALID, replacement, error))
        return Ok(Some(changed).filter(lambda value: value != text))

    return (
        catch(re.compile, exception=re.PatternError)(properties.find if properties.regex else re.escape(properties.find), 0 if properties.case else re.IGNORECASE)
        .map_error(partial(Fault.of, Reason.INVALID, properties.find))
        .bind(lambda pattern: accumulated(planned_edits(node, partial(substituted, pattern)) for node in nodes if isinstance(node, bpy.types.CompositorNodeOutputFile | bpy.types.NodeFrame)))
        .map(lambda groups: tuple(chain.from_iterable(groups)))
    )


def applied_renames(renames: tuple[Rename, ...], unmatched: str) -> Outcome[Answer]:
    """Writes original requests after freeing renamed items for swaps, unchanged when every request matches its current text."""
    match tuple(rename for rename in renames if rename.requested != rename.before):
        case ():
            return Ok(Unchanged(reason=unmatched))
        case changed:
            taken = {
                *(rename.before for rename in changed),
                *(rename.requested for rename in changed),
                *(item.name for rename in changed if isinstance(rename.node, bpy.types.CompositorNodeOutputFile) for item in rename.node.file_output_items),
            }

            def reported(writes: tuple[Outcome[object], ...]) -> Outcome[Answer]:
                return tallied(writes, (("INFO", f"Requested {len(changed)} fields across {len({rename.node.name for rename in changed})} nodes"),))

            return accumulated(
                written(rename.owner, (rename.prop.identifier,), next(f"{index}{'_' * number}" for number in count() if f"{index}{'_' * number}" not in taken))
                for index, rename in enumerate(changed)
                if rename.owner is not rename.node
            ).bind(lambda _: reported(tuple(written(rename.owner, (rename.prop.identifier,), rename.requested) for rename in changed)))


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(
    Replace,
    condition=Some(EDITED),
    icon=Some("FILE_REFRESH"),
    invoke=Some(
        Suppressible[Replace](
            message=lambda context, properties: planned_replacements(context.selected_nodes, properties).map(
                lambda renames: "\n".join(f"{rename.node.name} · {rename.before} → {rename.requested}" for rename in renames)
            ),
            dialog=partial(bpy.types.WindowManager.invoke_props_dialog, width=400),
        )
    ),
)
def output_replace(call: Call[Replace]) -> Outcome[Answer]:
    """Replace text in selected paths, labels, and item names."""
    return planned_replacements(call.context.selected_nodes, call.properties).bind(lambda renames: applied_renames(renames, "No selected path holds find text"))


@Operator.of(
    Bump,
    condition=Some(
        EDITED
        & Setting(
            descriptor=Descriptor(root=bpy.types.SpaceNodeEditor, owner=("edit_tree", "nodes"), prop=bpy.types.Nodes.bl_rna.properties["active"]),
            accepted=(bpy.types.CompositorNodeOutputFile.__name__,),
        )
    ),
    options=frozenset({"UNDO_GROUPED"}),
    undo_group=Some("output_version"),
)
def output_version(call: Call[Bump]) -> Outcome[Answer]:
    """Move version tokens in active File Output node."""
    match call.context.active_node:
        case bpy.types.CompositorNodeOutputFile() as node:
            return planned_edits(node, lambda text: Ok(stepped(text, call.properties.offset))).bind(lambda renames: applied_renames(renames, "No version token in node paths"))
        case _:
            return Error(Fault.of(Reason.ABSENT, "bpy.context", member="active_node"))


@Operator.of(Empty, icon=Some("ADD"))
def output_take(call: Call[Empty]) -> Outcome[Answer]:
    """Set scene take past matching written files."""
    return joined(
        lambda paths, scene: paths.took(scene, today()).map(lambda version: Done(notes=(("INFO", f"Version {version}"),))), ScenePaths().bound(call.identity), rooted(bpy.types.Scene, call.context)
    )


@Operator.of(Empty, icon=Some("FILE_FOLDER"), options=frozenset())
def output_folder(call: Call[Empty]) -> Outcome[Answer]:
    """Open deepest existing output folder."""
    return (
        rooted(bpy.types.Scene, call.context)
        .bind(lambda scene: frame_file(scene.render, scene.frame_current))
        .bind(lambda file: called(bpy.ops.wm.path_open, {"filepath": str(existing(file.parent))}))
        .map(lambda _: Done())
    )


class ScenePaths(msgspec.Struct, frozen=True, kw_only=True):
    """Scene grammar attachment with replace, version, take, and folder commands, and the section of take and folder over the grammar store and its presets."""

    key: ClassVar[Key] = "output_paths"

    @staticmethod
    @contextmanager
    def changed(identity: Identity) -> Generator[Changed]:
        """Defers update writes to main thread for attachment lifetime."""
        with identity.scheduler.deferred(
            lambda handle: handle.resolve().bind(lambda scene: ScenePaths().bound(identity).bind(lambda pathed: pathed.recomposed(scene, today()))).map(lambda _: NOTHING)
        ) as write:
            yield lambda group, _context: write(Handle.of(group.id_data))

    attachment: ClassVar[Attachment[Outputs]] = Attachment(key="outputs", form=Outputs, owner=bpy.types.Scene, changed=Some(changed))
    prerequisites: ClassVar[tuple[Registrable, ...]] = (attachment,)
    section: ClassVar[Section] = Section(
        key=key, rows=(OperatorButton(target=output_take), OperatorButton(target=output_folder)), store=Some(Store(attachment=attachment, presets=Some(Preset(key=key, decoder=SNAPSHOT_DECODER))))
    )

    def bound(self, identity: Identity) -> Outcome[Pathed]:
        """Binds registered scene settings."""
        return self.attachment.bound(identity).map(lambda attached: Pathed(attached=attached, stored=self.stored(identity)))

    @staticmethod
    def stored(identity: Identity) -> Stored[OutputPath]:
        """Names persistent render paths shared by preparation, rendering, and finishing."""
        return Stored.keyed(
            identity, "output_path", msgspec.msgpack.Decoder(OutputPath, dec_hook=lambda kind, value: kind(value)), enc_hook=Some(lambda value: value.as_posix() if isinstance(value, Path) else value)
        )

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Returns commands and refresh handlers, deferring msgbus notifications to the main-thread scheduler."""

        def refreshed(saving: Option[Path]) -> Outcome[None]:
            return self.bound(identity).bind(lambda pathed: pathed.refreshed(identity, today(), saving))

        current = partial(refreshed, NOTHING)
        with identity.scheduler.deferred(lambda: current().map(lambda _: NOTHING)) as schedule:

            def queued() -> Outcome[None]:
                schedule()
                return Ok(None)

            yield (
                output_replace,
                output_version,
                output_take,
                output_folder,
                FileHandlerHook(handlers=bpy.app.handlers.load_post, body=lambda _: current()),
                FileHandlerHook(handlers=bpy.app.handlers.save_pre, body=partial(located, refreshed)),
                FileHandlerHook(handlers=bpy.app.handlers.save_post, body=lambda _: current()),
                *(
                    Subscription(owner=owner, setting=owner.bl_rna.properties[key], body=queued)
                    for owner, key in ((bpy.types.ViewLayer, "name"), (bpy.types.Scene, "view_layers"), (bpy.types.PreferencesFilePaths, "render_output_directory"))
                ),
            )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodePaths", "OutputPath", "Pathed", "ScenePaths", "file_output_path", "frame_file", "frame_views", "image_path", "output_replace", "output_version", "today", "view_path"]
