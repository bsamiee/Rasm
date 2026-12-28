"""Native render and File Output path resolution."""

from functools import partial
import math
import ntpath
import os
from pathlib import Path
import re
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.render.cameras.views import render_views
from rasm.render.formats import file_format_owner, OutputFormat
from rasm.render_jobs.outputs import TextKey

# --- [VALUES] ---------------------------------------------------------------------------

PROJECT_ROOT: Final = "project_root"
NATIVE: Final = MappingProxyType({TextKey.SCENE: "scene_name", TextKey.CAMERA: "camera_name", TextKey.FILE: "blend_name"})
CAPACITY: Final = Descriptor.of(bpy.types.RenderSettings, "filepath", bpy.types.StringProperty).prop.length_max
IMAGE_EXTENSIONS: Final[tuple[str, ...]] = tuple(bpy.path.__dict__["extensions_image"])

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FILES]


def frame_views(render: bpy.types.RenderSettings, *, individual: bool | None = None) -> tuple[Option[bpy.types.SceneRenderView], ...]:
    """Returns one entry per independently written view, or one entry for a shared file."""
    split = render.image_settings.views_format == "INDIVIDUAL" if individual is None else individual
    return tuple(map(Some, render_views(render))) if render.use_multiview and split else (NOTHING,)


def frame_file(render: bpy.types.RenderSettings, frame: int, *, preview: bool = False, view: Option[bpy.types.SceneRenderView] = NOTHING) -> Outcome[Path]:
    """Returns the native animation file path via `RenderSettings.frame_path`, with templates, frame, preview, and camera-view suffix resolved."""
    return (
        catch(render.frame_path, exception=RuntimeError)(frame=frame, preview=preview, view=view.map(lambda held: held.name).default_value(""))
        .map(Path)
        .map_error(partial(Fault.of, BlenderReason.REFUSED, render))
    )


def image_path(
    scene: bpy.types.Scene,
    base: str,
    extension: str,
    view: Option[bpy.types.SceneRenderView],
    *,
    use_extension: bool,
    animation_frame: int | None = None,
    node: bpy.types.CompositorNodeOutputFile | None = None,
) -> Outcome[str]:
    """Resolves a scene still or native File Output template in Blender's expansion order."""
    variables = _template_variables(scene, node)

    def replaced(token: re.Match[str]) -> str:
        match token[0]:
            case "{{" | "}}":
                return token[0][0]
            case "{" | "}":
                raise ValueError(f"Unbalanced template brace at position {token.start()}")
            case _:
                return _template_value(variables[token[1]], token[2])

    try:
        absolute = _absolute_path(_path_bytes(re.sub(r"\{\{|\}\}|\{([^{}:]*)(?::([^{}]*))?\}|[{}]", replaced, _path_bytes(base, 10))))
        match animation_frame, absolute.endswith(os.sep):
            case int(frame), _:
                named = _path_frame(absolute, frame, 4)
            case None, True:
                named = path_suffix(absolute, bpy.app.translations.pgettext_data("Untitled"))
            case _:
                named = absolute
        suffix = view.map(lambda held: held.file_suffix).default_value("") if scene.render.use_multiview else ""
        actual = path_suffix(named, suffix)
        accepted = {".jpg": (".jpg", ".jpeg"), ".tif": (".tif", ".tiff")}.get(extension, (extension,))
        lower = actual.lower()
        if not use_extension or lower.endswith(accepted):
            return Ok(actual)
        replace = lower.endswith(IMAGE_EXTENSIONS)
        target = ntpath.splitext(actual)[0] if replace else actual.rstrip(".")
        suffixed = f"{target}{extension}"
        return Ok(suffixed if len(os.fsencode(suffixed)) < CAPACITY else actual if replace else target)
    except (KeyError, OverflowError, ValueError) as error:
        return Error(Fault.of(Reason.INVALID, base, error))


def written_out(text: str, source: Path | None, /) -> str:
    """Returns a path template with what it takes from the open file written out, `//`, `{blend_name}` and `{blend_dir}`, so a copy saved elsewhere names the same place."""
    if source is None:
        return bpy.path.abspath(text)
    held = {key: os.fsdecode(bpy.path.template_escape(value)) for key, value in _file_variables(str(source)).items()}
    spelled = re.sub(r"\{\{|\}\}|\{(\w+?)(?:_lib)?\}", lambda token: held.get(token[1] or "", token[0]), text)
    return bpy.path.abspath(spelled, start=held["blend_dir"])


def file_output_path(
    scene: bpy.types.Scene,
    node: bpy.types.CompositorNodeOutputFile,
    frame: int,
    *,
    animation: Option[bool],
    item: Option[bpy.types.NodeCompositorFileOutputItem] = NOTHING,
    view: Option[bpy.types.SceneRenderView] = NOTHING,
) -> Outcome[Path]:
    """Resolves the producing node's native paths for the requested render mode and view."""
    directory = node.directory
    separator = "" if directory.endswith((os.sep, os.altsep or os.sep)) else os.sep
    base = _path_bytes(f"{directory}{separator}{node.file_name}{item.map(lambda held: held.name).default_value('')}")

    def predicted(suffix: str, *, animated: bool) -> Outcome[Path]:
        text, number = (base, frame) if animated else (_path_frame(base, frame, 0), None)
        return image_path(scene, text, suffix, view, use_extension=node.use_file_extension, animation_frame=number, node=node).map(Path)

    def chosen(suffix: str) -> Outcome[Path]:
        match animation:
            case Some(mode):
                return predicted(suffix, animated=mode)
            case _:
                return combined(predicted(suffix, animated=False), predicted(suffix, animated=True)).bind(
                    lambda still, animated: Ok(still) if still == animated else Error(Fault.of(Reason.UNMET, node, (still, animated), member="render mode for distinct still and animation paths"))
                )

    settings = file_format_owner(node, item.to_optional()).format
    suffix = option.of_optional(OutputFormat.stored(settings).extension) if node.use_file_extension else Some("")
    return suffix.to_result_with(lambda: Fault.of(Reason.OUTSIDE, settings, settings.file_format, member="still image extension")).bind(chosen)


# --- [TEMPLATES]


def project_path_variable(project: bpy.types.BlenderProject, name: str) -> Option[str]:
    """Returns the native path spelling of a project directory variable."""
    return Some(project.root_path) if name == PROJECT_ROOT else option.of_optional(project.variables.get(name)).bind(_project_path_value)


def _project_path_value(variable: bpy.types.ProjectVariable) -> Option[str]:
    match variable:
        case bpy.types.ProjectVariableFilepath(value=value) | bpy.types.ProjectVariableString(subtype="FILEPATH", value=value):
            return Some(value)
        case _:
            return NOTHING


def _template_value(held: str | float, specifier: str | None, /) -> str:
    match held, specifier:
        case _, None:
            return str(held)
        case int() | float(), str(spec) if re.fullmatch(r"#+|#*\.#+", spec):
            integer, _, fraction = spec.partition(".")
            width, digits = len(integer), len(fraction)
            match held, digits:
                case int(), _:
                    return f"{held:0{width}d}" + ("." + "0" * digits if digits else "")
                case float(), 0:
                    decimal, integral = math.modf(held)
                    rounded = int(integral) + (int(math.copysign(1, decimal)) if abs(decimal) >= 0.5 else 0)
                    return f"{rounded:0{width}d}"
                case _, _:
                    return f"{held:0{width + digits + 1 if width else 0}.{digits}f}"
        case _:
            raise ValueError(f"Invalid format specifier {specifier!r} for {held!r}")


def _template_variables(scene: bpy.types.Scene, node: bpy.types.CompositorNodeOutputFile | None) -> dict[str, str | int | float]:
    render = scene.render
    global_file = bpy.data.filepath
    library = (node.id_data or scene).library if node is not None else scene.library
    library_file = bpy.path.abspath(library.filepath, library=library.parent) if library is not None else global_file
    project = bpy.data.project
    return {
        "resolution_x": render.resolution_x * render.resolution_percentage // 100,
        "resolution_y": render.resolution_y * render.resolution_percentage // 100,
        "fps": render.fps / render.fps_base,
        NATIVE[TextKey.SCENE]: _sanitize_filename(scene.name),
        **({NATIVE[TextKey.CAMERA]: _sanitize_filename(scene.camera.name)} if scene.camera is not None else {}),
        **({"node_name": _sanitize_filename(node.name)} if node is not None else {}),
        **{f"{key}{suffix}": value for suffix, file in (("", global_file), ("_lib", library_file)) for key, value in _file_variables(file).items()},
        **(
            {variable.name: value for variable in reversed(tuple(project.variables)) for value in _template_variable_value(variable).to_list()}
            | {PROJECT_ROOT: _path_bytes(project.root_path), "project_name": _sanitize_filename(project.name)}
            if project is not None
            else {}
        ),
    }


def _file_variables(file: str) -> dict[str, str]:
    if not file:
        return {NATIVE[TextKey.FILE]: bpy.app.translations.pgettext_data("Unsaved"), "blend_dir": "./"}
    return {NATIVE[TextKey.FILE]: _path_bytes(ntpath.splitext(ntpath.basename(file))[0]), "blend_dir": _path_bytes(f"{Path(file).parent}{os.sep}")}


def _template_variable_value(variable: bpy.types.ProjectVariable) -> Option[str | int | float]:
    match _project_path_value(variable), variable:
        case Some(value), _:
            return Some(_path_bytes(value))
        case _, bpy.types.ProjectVariableString(value=value):
            return Some(_sanitize_filename(value))
        case _, bpy.types.ProjectVariableInteger(value=value) | bpy.types.ProjectVariableFloat(value=value):
            return Some(value)
        case _:
            return NOTHING


# --- [SPELLING]


def path_suffix(text: str, suffix: str) -> str:
    """Inserts a suffix before the extension if it fits the native path buffer."""
    stem, previous = ntpath.splitext(text)
    return f"{stem}{suffix}{previous}" if len(os.fsencode(text)) + len(os.fsencode(suffix)) < CAPACITY else text


def _path_bytes(text: str, reserve: int = 0) -> str:
    return os.fsdecode(os.fsencode(text)[: CAPACITY - 1 - reserve])


def _path_frame(text: str, frame: int, digits: int) -> str:
    match re.search(r"#+(?=[^#/\\]*\Z)", text):
        case re.Match() as hashes:
            start, end = hashes.span()
            width = len(hashes[0])
            return _path_bytes(f"{text[:start]}{frame:0{width + (frame < 0)}d}{text[end:]}")
        case _ if digits and len(os.fsencode(text)) + digits < CAPACITY:
            return _path_bytes(f"{text}{frame:0{digits + (frame < 0)}d}")
        case _:
            return text


def _sanitize_filename(value: str) -> str:
    safe = re.sub(r'[\x01-\x1f/\\?*:|"<>]', "_", _path_bytes(value))
    dotted = f"_{safe[1:]}" if safe and not safe.strip(".") else safe
    if os.name != "nt" or not dotted:
        return dotted
    trimmed = f"{dotted[:-1]}_" if dotted.endswith(".") else dotted
    return f"_{trimmed[1:]}" if re.match(r"(?:con|prn|aux|null|com[1-9]|lpt[1-9])(?:\.|\Z)", dotted, re.IGNORECASE | re.ASCII) else trimmed


def _absolute_path(text: str) -> str:
    mounted = f"/{text[0].lower()}{text[2:]}" if os.name != "nt" and re.match(r"[A-Za-z]:[/\\]", text) else text
    prefix = 4 if mounted.startswith("\\\\?\\") else 2 if mounted.startswith("\\\\") else 0
    slashed = mounted[:prefix] + mounted[prefix:].replace("\\", "/")
    absolute = _path_bytes(f"{bpy.path.abspath('//')}{slashed[2:]}" if slashed.startswith("//") else bpy.path.abspath(slashed))
    native = absolute.replace(os.altsep or os.sep, os.sep)
    tail = native.rpartition(os.sep)[2]
    normalized = os.path.normpath(native[:-1] if tail == "." and native.endswith(os.sep + ".") else native) if native else native
    directory = normalized if normalized.endswith(os.sep) else f"{normalized}{os.sep}"
    match tail:
        case "." if native.endswith(os.sep + "."):
            return f"{directory}."
        case "" | ".." if native and (not tail or ntpath.basename(normalized) not in {".", ".."}):
            return directory
        case _:
            return normalized


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["file_output_path"]
