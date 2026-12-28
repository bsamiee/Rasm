"""Scene output naming, roots, and take selection."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
import datetime
from functools import partial
import os
from pathlib import Path
import posixpath
from typing import Annotated, ClassVar, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.definitions import Update
from rasm.addons.settings.presets import Preset
from rasm.blend_files.session import BlendFile
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import nearest_folder, remove_file
from rasm.records.transactions import commit
from rasm.render.cameras.views import render_views
from rasm.render.paths.edits import output_replace, output_version
from rasm.render.paths.images import frame_file, frame_views, NATIVE, project_path_variable
from rasm.render_jobs.outputs import Field, Fields, NumberField, NumberKey, Output, OutputName, TextField, TextKey

# --- [TYPES] ----------------------------------------------------------------------------


class Outputs(bpy.types.PropertyGroup):
    """Scene output template, source-file grammar, take, and project-variable root."""

    template: Annotated[str, bpy.props.StringProperty(name="Template", description="Written file path under output folder", default="{file}/v{version:3}/{layer}/{pass}/{frame:4}")]
    stem: Annotated[str, bpy.props.StringProperty(name="File Name Grammar", description="Project, shot, and take grammar of blend file name", default="{project}_{shot}")]
    version: Annotated[int, bpy.props.IntProperty(name="Version", description="Take when file name holds none", min=1, default=1)]
    use_variable: Annotated[bool, bpy.props.BoolProperty(name="Project Variable", description="Root outputs under a project path variable, preferences output folder when off")]
    variable: Annotated[str, bpy.props.StringProperty(name="Variable", description="Project path variable", default="renders")]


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
            parsed = blend.to_result_with(lambda: Fault.of(BlenderReason.REQUIRED, Pathed.unsaved.message)).bind(lambda path: stem.parse(path.stem)) if words or counted else Ok(Fields())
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

        return combined(OutputName.of(outputs.template), OutputName.of(outputs.stem)).bind(built)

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

        def active() -> Outcome[bpy.types.ViewLayer]:
            with bpy.context.temp_override(scene=scene):
                return context_member(bpy.context, bpy.types.ViewLayer)

        return layer.map(Ok).default_with(active).bind(lambda held: self.text(held.name, Output.PREVIEW)).map(lambda text: posixpath.join(self.root, text))

    def literal(self, layer: str, output: Output, item: Option[str], frame: int, *, suffix: Option[str] = NOTHING) -> Outcome[Path]:
        """Composes a frame's literal filename and suffix under its output root."""
        fields = self.filled_fields(layer, output, item)
        return self.name.path(self.base, msgspec.structs.replace(fields, numbers={**fields.numbers, NumberKey.FRAME: frame}), suffix=suffix.default_value(""))

    def next_version(self, scene: bpy.types.Scene, *, selections: tuple[Fields, ...] | None = None) -> int:
        """Returns the next take across requested layer and output fields, ignoring date."""
        keys = self.name.keys - {TextKey.DATE}
        fields = tuple(
            Fields(texts={key: value for key, value in selection.texts.items() if key in keys}, numbers=selection.numbers)
            for selection in ((Fields(texts=self.fields.texts),) if selections is None else selections)
        )
        return self.name.next_version(self.base, fields, stem_suffixes=tuple(view.file_suffix for view in render_views(scene.render)))

    def removed(self, scene: bpy.types.Scene, frames: range) -> Outcome[None]:
        """Removes scene outputs under job root."""

        def dropped(frame: int, view: Option[bpy.types.SceneRenderView]) -> Outcome[None]:
            return frame_file(scene.render, frame, view=view).bind(lambda file: remove_file(file).map(lambda _: None) if bpy.path.is_subdir(str(file), str(self.base)) else Ok(None))

        views = frame_views(scene.render)
        return accumulated(dropped(frame, view) for frame in frames for view in views).map(lambda _: None)


class Pathed(msgspec.Struct, frozen=True, kw_only=True):
    """Bound scene output settings and shared native descriptors."""

    filepath: ClassVar[Descriptor] = Descriptor(root=bpy.types.RenderSettings, prop=bpy.types.RenderSettings.bl_rna.properties["filepath"])
    directory: ClassVar[Descriptor] = Descriptor(root=bpy.types.CompositorNodeOutputFile, prop=bpy.types.CompositorNodeOutputFile.bl_rna.properties["directory"])
    file_name: ClassVar[Descriptor] = Descriptor(root=bpy.types.CompositorNodeOutputFile, prop=bpy.types.CompositorNodeOutputFile.bl_rna.properties["file_name"])
    unsaved: ClassVar[Condition] = ~Equals(descriptor=Descriptor(root=bpy.types.Context, owner="blend_data", prop=bpy.types.BlendData.bl_rna.properties["filepath"]), accepted=("",))
    attached: Attached[Outputs]
    stored: RecordProperty[OutputPath]

    def path(self, scene: bpy.types.Scene, day: datetime.date, saving: Option[Path] = NOTHING) -> Outcome[OutputPath]:
        """Returns stored render path, else composes scene settings at day for the file being saved or the session file."""

        def composed() -> Outcome[OutputPath]:
            blend = saving.or_else_with(lambda: option.of_optional(BlendFile.current().path))
            outputs = self.attached.struct(scene)
            return _root(outputs, blend).bind(lambda root: OutputPath.of(outputs, scene, root, blend, day))

        return self.stored.read(scene).bind(lambda held: held.map(Ok).default_with(composed))

    @staticmethod
    def node(path: OutputPath, layer: str, output: Output, passes: tuple[str, ...], *, layered: bool) -> Outcome[NodePaths]:
        """Builds node members and requested item names for one multilayer file or a file per item."""
        return (
            path.text(layer, output).map(
                lambda text: NodePaths(members={Pathed.directory: path.root, Pathed.file_name: text}, items=passes if TextKey.LAYER in path.name.keys else tuple(f"{layer}.{name}" for name in passes))
            )
            if layered
            else accumulated(path.text(layer, output, Some(name)) for name in passes).map(lambda texts: NodePaths(members={Pathed.directory: path.root, Pathed.file_name: ""}, items=texts))
        )

    def recomposed(self, scene: bpy.types.Scene, day: datetime.date, saving: Option[Path] = NOTHING) -> Outcome[None]:
        """Writes scene output at `day` when native value differs."""
        return self.path(scene, day, saving).bind(lambda path: path.scene_output(scene)).bind(lambda text: self.filepath.write(scene.render, text)).map(lambda _: None)

    def placed(self, scene: bpy.types.Scene, path: OutputPath) -> Outcome[OutputPath]:
        """Stores the path and writes it to the scene's render settings."""

        def place(text: str) -> Outcome[OutputPath]:
            with ExitStack() as rollback:
                return commit(write(scene.render, {self.filepath.prop.identifier: text}, scope=rollback).bind(lambda _: self.stored.write(scene, path)).map(lambda _: path), rollback)

        return path.scene_output(scene).bind(place)

    def refreshed(self, day: datetime.date, saving: Option[Path] = NOTHING) -> Outcome[None]:
        """Recomposes stored scenes at `day` except runtime scenes."""
        return accumulated(self.recomposed(scene, day, saving) for scene in bpy.data.scenes if self.attached.stored(scene) and not scene.is_runtime_data).map(lambda _: None)

    def took(self, scene: bpy.types.Scene, day: datetime.date) -> Outcome[int]:
        """Writes next take from one settings snapshot."""

        def wrote(path: OutputPath) -> Outcome[int]:
            version = path.next_version(scene)
            return write(self.attached.struct(scene), {"version": version}).map(lambda _: version)

        return self.path(scene, day).bind(wrote)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _root(outputs: Outputs, blend: Option[Path]) -> Outcome[tuple[str, Path]]:
    def resolved(paths: tuple[str, str]) -> Outcome[tuple[str, Path]]:
        native, folder = paths
        base = Path(bpy.path.abspath(folder, start=blend.map(lambda file: str(file.parent)).to_optional()))
        return Ok((native, base)) if base.is_absolute() else Error(Fault.of(BlenderReason.REQUIRED, f"saved file or absolute output folder, {folder} resolving against the working directory"))

    match outputs.use_variable:
        case True:
            return (
                option
                .of_optional(bpy.data.project)
                .bind(lambda project: project_path_variable(project, outputs.variable))
                .to_result_with(lambda: Fault.of(Reason.ABSENT, "Blender project path variable", member=outputs.variable))
                .bind(lambda folder: resolved((f"{{{outputs.variable}}}", folder)))
            )
        case False:
            return (
                context_member(bpy.context, bpy.types.Preferences)
                .map(lambda preferences: preferences.filepaths.render_output_directory)
                .bind(lambda folder: resolved((os.fsdecode(bpy.path.template_escape(folder)), folder)))
            )


def today() -> datetime.date:
    """Returns the local calendar date an entry point composes output paths at, read once per entry."""
    return datetime.datetime.now(datetime.UTC).astimezone().date()


@Operator.of(icon="ADD")
def output_take(call: Call) -> Outcome[OperatorResult]:
    """Set scene take past matching written files."""
    return combined(ScenePaths().bound(call.addon), context_member(call.context, bpy.types.Scene)).bind(
        lambda paths, scene: paths.took(scene, today()).map(lambda version: Finished(reports=(("INFO", f"Version {version}"),)))
    )


@Operator.of(icon="FILE_FOLDER", options=frozenset())
def output_folder(call: Call) -> Outcome[OperatorResult]:
    """Open deepest existing output folder."""
    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: frame_file(scene.render, scene.frame_current))
        .bind(lambda file: call_operator(bpy.ops.wm.path_open, {"filepath": str(nearest_folder(file.parent))}))
        .map(lambda _: Finished())
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


class ScenePaths(msgspec.Struct, frozen=True, kw_only=True):
    """Scene grammar attachment with replace, version, take, and folder commands, and the panel of take and folder over the grammar store and its presets."""

    key: ClassVar[Identifier] = "output_paths"

    @staticmethod
    @contextmanager
    def changed(addon: Addon) -> Generator[Update]:
        """Defers update writes to main thread for attachment lifetime."""
        with addon.scheduler.deferred(
            lambda handle: handle.resolve().bind(lambda scene: ScenePaths().bound(addon).bind(lambda pathed: pathed.recomposed(scene, today()))).map(lambda _: NOTHING)
        ) as write:
            yield lambda group, _context: write(IdReference.of(group.id_data))

    attachment: ClassVar[Attachment[Outputs]] = Attachment(key="outputs", form=Outputs, owner=bpy.types.Scene, update=changed)
    prerequisites: ClassVar[tuple[Declaration, ...]] = (attachment,)
    panel: ClassVar[Panel] = Panel(key=key, items=(Button(output_take), Button(output_folder), Form(attachment, presets=Preset(key=key, decoder=msgspec.json.Decoder(Snapshot)))), default_closed=True)

    def bound(self, addon: Addon) -> Outcome[Pathed]:
        """Binds registered scene settings."""
        return self.attachment.bound(addon).map(lambda attached: Pathed(attached=attached, stored=self.stored(addon)))

    @staticmethod
    def stored(addon: Addon) -> RecordProperty[OutputPath]:
        """Names persistent render paths shared by preparation, rendering, and finishing."""
        return RecordProperty.of(
            addon.manifest.id,
            "output_path",
            msgspec.msgpack.Decoder(OutputPath, dec_hook=lambda kind, value: kind(value)),
            enc_hook=Some(lambda value: value.as_posix() if isinstance(value, Path) else value),
        )

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Returns commands and refresh handlers, deferring msgbus notifications to the main-thread scheduler."""

        def refreshed(saving: Option[Path]) -> Outcome[None]:
            return self.bound(addon).bind(lambda pathed: pathed.refreshed(today(), saving))

        current = partial(refreshed, NOTHING)
        with addon.scheduler.deferred(lambda: current().map(lambda _: NOTHING)) as schedule:

            def queued() -> Outcome[None]:
                schedule()
                return Ok(None)

            yield (
                output_replace,
                output_version,
                output_take,
                output_folder,
                Handler(bpy.app.handlers.load_post, lambda _: current()),
                Handler(bpy.app.handlers.save_pre, lambda path: refreshed(Some(Path(path)) if path else NOTHING)),
                Handler(bpy.app.handlers.save_post, lambda _: current()),
                *(Subscription(owner, (key,), queued) for owner, key in ((bpy.types.ViewLayer, "name"), (bpy.types.Scene, "view_layers"), (bpy.types.PreferencesFilePaths, "render_output_directory"))),
            )


def path_version(addon: Addon, scene: bpy.types.Scene, /) -> int | None:
    """Returns the version in the path a scene renders to, `None` where its template has none or the add-on composes no paths."""
    path = ScenePaths().bound(addon).bind(lambda paths: paths.path(scene, today())).to_option().filter(lambda held: NumberKey.VERSION in held.name.keys)
    return path.bind(lambda held: option.of_optional(held.fields.numbers.get(NumberKey.VERSION))).to_optional()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodePaths", "OutputPath", "Outputs", "Pathed", "ScenePaths", "output_folder", "output_take", "path_version", "today"]
