"""Where a scene writes its files: a path composed from a template, and the settings an extension composes it from."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
import datetime
from functools import partial
import os
from pathlib import Path
import posixpath
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import reconciling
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
from rasm.records.files import nearest_folder
from rasm.records.transactions import commit, unwrap
from rasm.render.cameras import render_views
from rasm.render.paths.edits import Bump, output_replace, output_version, Replace
from rasm.render.paths.images import frame_file, NATIVE, project_path_variable
from rasm.render_jobs.outputs import Field, Fields, NumberField, NumberKey, Output, OutputName, TextField, TextKey

# --- [VALUES] ---------------------------------------------------------------------------

STEM: Final = "{project}_{shot}"
SAVED_FILE: Final[Condition] = ~Equals(descriptor=Descriptor(root=bpy.types.Context, owner="blend_data", prop=bpy.types.BlendData.bl_rna.properties["filepath"]), accepted=("",))

# --- [TYPES] ----------------------------------------------------------------------------


class Outputs(bpy.types.PropertyGroup):
    """Scene output template, source-file grammar, take, and project-variable root."""

    template: Annotated[str, bpy.props.StringProperty(name="Template", description="Written file path under output folder", default="{file}/v{version:3}/{layer}/{pass}/{frame:4}")]
    stem: Annotated[str, bpy.props.StringProperty(name="File Name Grammar", description="Project, shot, and take grammar of blend file name", default=STEM)]
    version: Annotated[int, bpy.props.IntProperty(name="Version", description="Take when file name holds none", min=1, default=1)]
    use_variable: Annotated[bool, bpy.props.BoolProperty(name="Project Variable", description="Root outputs under a project path variable, preferences output folder when off")]
    variable: Annotated[str, bpy.props.StringProperty(name="Variable", description="Project path variable", default="renders")]


class OutputPath(msgspec.Struct, frozen=True, kw_only=True):
    """Where a scene writes its files: a template below a folder, with what each field stands for.

    `root` is the folder as Blender's own paths spell it, `base` the same folder on disk.
    """

    name: OutputName
    root: str
    base: Path
    fields: Fields
    orders: Mapping[str, int]
    spelled: frozenset[TextKey] = frozenset(NATIVE)

    @classmethod
    def of(
        cls,
        scene: bpy.types.Scene,
        template: str,
        /,
        *,
        folder: Path | str | None = None,
        variable: str | None = None,
        stem: str = STEM,
        version: int = 1,
        file: Path | None = None,
        day: datetime.date | None = None,
    ) -> Outcome[Self]:
        """Fills a template such as `{shot}/v{version:3}/{layer}/{pass}/{frame:4}` from a scene and the name of its file.

        Args:
            scene: Scene that writes the files.
            template: Path below the folder, without an extension.
            folder: Folder of the files, `//` standing for that of the file. `None` takes the output folder of the preferences, or the one `variable` names.
            variable: Path variable of the open project, with `folder` below it, so every machine finds the files where its project keeps them.
            stem: What the name of the file states, read where the template has one of the same fields.
            version: Version where the name of the file states none.
            file: File the scene is from. `None` takes the open one.
            day: Day of `{date}`. `None` takes today.

        Returns:
            The path, or the faults of a template, a name of another form, a missing variable, or a folder that depends on where Blender started.
        """
        source = BlendFile.current().path if file is None else file

        def filled(name: OutputName, stated: OutputName, root: tuple[str, Path]) -> Outcome[Self]:
            found = Ok(Fields()) if name.keys.isdisjoint(stated.keys) else Error(Fault.of(BlenderReason.REQUIRED, SAVED_FILE.message)) if source is None else stated.parse(source.stem)
            texts = {
                TextKey.SCENE: scene.name,
                TextKey.DATE: (today() if day is None else day).isoformat(),
                TextKey.FILE: bpy.app.translations.pgettext_data("Unsaved") if source is None else source.stem,
                **({} if scene.camera is None else {TextKey.CAMERA: scene.camera.name}),
            }
            return found.map(
                lambda held: cls(
                    name=name,
                    root=root[0],
                    base=root[1],
                    fields=Fields(texts={**texts, **held.texts}, numbers={NumberKey.VERSION: held.numbers.get(NumberKey.VERSION, version)}),
                    orders={layer.name: position for position, layer in enumerate(scene.view_layers, 1)},
                )
            )

        return combined(OutputName.of(template), OutputName.of(stem), _root(folder, variable, source)).bind(filled)

    # --- [VARIANTS]

    @property
    def version(self) -> int:
        """Version the files get."""
        return self.fields.numbers[NumberKey.VERSION]

    def versioned(self, version: int) -> "OutputPath":
        """Returns the path under another version."""
        return msgspec.structs.replace(self, fields=msgspec.structs.replace(self.fields, numbers={**self.fields.numbers, NumberKey.VERSION: version}))

    def under(self, folder: Path) -> "OutputPath":
        """Returns the path below another folder."""
        return msgspec.structs.replace(self, base=folder, root=_escaped(folder.as_posix()))

    def beside(self, folder: Path) -> "OutputPath":
        """Returns the path as a file saved in a folder names it, so a machine that mounts both elsewhere finds it from the file."""
        return msgspec.structs.replace(self, root=_escaped(relative_text(str(self.base), folder)))

    @property
    def resolved(self) -> "OutputPath":
        """The path with its folder and file name written out, so a copy of the file saved elsewhere writes to the same place."""
        return msgspec.structs.replace(self.under(self.base), spelled=self.spelled - {TextKey.FILE})

    def next_version(self, scene: bpy.types.Scene, *, selections: tuple[Fields, ...] | None = None) -> int:
        """Returns the version after the last one on disk, whatever its day. `selections` are the cameras and layers it has to be free for."""
        keys = self.name.keys - {TextKey.DATE}
        fields = tuple(
            Fields(texts={key: value for key, value in selection.texts.items() if key in keys}, numbers=selection.numbers)
            for selection in ((Fields(texts=self.fields.texts),) if selections is None else selections)
        )
        return self.name.next_version(self.base, fields, stem_suffixes=tuple(view.file_suffix for view in render_views(scene.render)))

    # --- [FILES]

    def file(self, layer: str, output: Output, frame: int, /, *, item: str | None = None, suffix: str = "") -> Outcome[Path]:
        """Returns the path of one file on disk, `item` naming its pass and `suffix` ending with its extension."""
        fields = self._filled(layer, output, item)
        return self.name.path(self.base, msgspec.structs.replace(fields, numbers={**fields.numbers, NumberKey.FRAME: frame}), suffix=suffix)

    def template(self, layer: str, output: Output, item: str | None = None, /) -> Outcome[str]:
        """Returns the path of one file below `root` the way Blender fills it in during a render, with `#` for each digit of the frame."""
        filled = self._filled(layer, output, item)
        return self.name.compose(msgspec.structs.replace(filled, texts={key: _escaped(value) for key, value in filled.texts.items()}), self._native)

    def picture(self, scene: bpy.types.Scene) -> Outcome[str]:
        """Returns the `render.filepath` that has a scene write its picture here."""
        with bpy.context.temp_override(scene=scene):
            active = context_member(bpy.context, bpy.types.ViewLayer)
        return active.bind(lambda layer: self.template(layer.name, Output.PREVIEW)).map(lambda text: posixpath.join(self.root, text))

    def _filled(self, layer: str, output: Output, item: str | None) -> Fields:
        order = self.orders.get(layer)
        return Fields(
            texts={**self.fields.texts, TextKey.LAYER: layer, TextKey.OUTPUT: output, TextKey.PASS: output if item is None else item},
            numbers={**self.fields.numbers, **({} if order is None else {NumberKey.ORDER: order})},
        )

    def _native(self, part: Field) -> Option[str]:
        match part:
            case TextField(key=key):
                return option.of_optional(NATIVE.get(key)).filter(lambda _: key in self.spelled).map(lambda name: f"{{{name}}}")
            case NumberField(key=NumberKey.FRAME, width=width):
                return Some("#" * width)
            case NumberField():
                return NOTHING

    # --- [SCENE]

    @staticmethod
    def read(scene: bpy.types.Scene, /, *, namespace: str, file: Path | None = None) -> "Outcome[Option[OutputPath]]":
        """Returns the path `write` gave a scene, a folder named from the file it is in found from there. `file` is the one a copy was made of, `None` for the open one."""

        def found(path: OutputPath) -> OutputPath:
            if not path.root.startswith("//"):
                return path
            folder = bpy.path.abspath(path.root.format(), start=None if file is None else str(file.parent))
            return msgspec.structs.replace(path, base=Path(os.path.abspath(folder)))

        return _stored(namespace).read(scene).map(lambda held: held.map(found))

    def keep(self, scene: bpy.types.Scene, /, *, namespace: str, scope: ExitStack) -> Outcome[Self]:
        """Keeps the path with a scene until the scope closes, its picture staying where it goes."""
        stored = _stored(namespace)
        prior = stored.read(scene).default_value(NOTHING)
        scope.callback(lambda: unwrap(prior.map(partial(stored.write, scene)).default_with(lambda: stored.remove(scene).map(lambda _: None))))
        return stored.write(scene, self).map(lambda _: self)

    def write(self, scene: bpy.types.Scene, /, *, namespace: str, scope: ExitStack | None = None) -> Outcome[Self]:
        """Has a scene render its picture to the path and keeps the path with it.

        Args:
            scene: Scene that renders.
            namespace: Owner of the kept path, an add-on's `manifest.id` or a script's own.
            scope: Scope that puts both back when it closes.

        Returns:
            The path, or the faults of a field it cannot fill or of a refused write.
        """

        def placed(text: str) -> Outcome[Self]:
            with ExitStack() as rollback:
                return commit(write(scene.render, {"filepath": text}, scope=rollback).bind(lambda _: self.keep(scene, namespace=namespace, scope=rollback)), rollback, scope)

        return self.picture(scene).bind(placed)


DECODER: Final = msgspec.msgpack.Decoder(OutputPath, dec_hook=lambda kind, value: kind(value))

# --- [OPERATIONS] -----------------------------------------------------------------------


def today() -> datetime.date:
    """Returns the local calendar date."""
    return datetime.datetime.now(datetime.UTC).astimezone().date()


def relative_text(path: str, folder: Path, /) -> str:
    """Returns a path as a file in a folder names it, an absolute one on another drive as it is and a last slash kept."""
    named = catch(lambda: bpy.path.relpath(path, start=str(folder)), exception=ValueError)().default_value(path).replace(os.sep, "/")
    return f"{named}/" if path.endswith(("/", os.sep)) and not named.endswith("/") else named


def _escaped(text: str, /) -> str:
    return os.fsdecode(bpy.path.template_escape(text))


def _stored(namespace: str, /) -> RecordProperty[OutputPath]:
    return RecordProperty.of(namespace, "output_path", DECODER, enc_hook=lambda value: value.as_posix() if isinstance(value, Path) else value)


def _root(folder: Path | str | None, variable: str | None, source: Path | None, /) -> Outcome[tuple[str, Path]]:
    """Returns the folder of the files as Blender's own paths spell it, and on disk."""

    def placed(native: str, text: str) -> Outcome[tuple[str, Path]]:
        base = Path(bpy.path.abspath(text, start=None if source is None else str(source.parent)))
        return Ok((native, base)) if base.is_absolute() else Error(Fault.of(BlenderReason.REQUIRED, f"saved file or absolute output folder, {text} resolving against the working directory"))

    def below(name: str, held: str) -> Outcome[tuple[str, Path]]:
        parts = () if folder is None else (os.fspath(folder),)
        return placed(posixpath.join(f"{{{name}}}", *map(_escaped, parts)), posixpath.join(held, *parts))

    match folder, variable:
        case _, str(name):
            return (
                option
                .of_optional(bpy.data.project)
                .bind(lambda project: project_path_variable(project, name))
                .to_result_with(lambda: Fault.of(Reason.ABSENT, "Blender project path variable", member=name))
                .bind(partial(below, name))
            )
        case None, _:
            held = context_member(bpy.context, bpy.types.Preferences).map(lambda preferences: preferences.filepaths.render_output_directory)
        case given, _:
            held = Ok(os.fspath(given))
    return held.bind(lambda text: placed(_escaped(text), text))


# --- [SETTINGS]


def _recomposed(addon: Addon, scene: bpy.types.Scene, file: Path | None = None) -> Outcome[None]:
    return ScenePaths.path(addon, scene, file=file).bind(lambda path: path.picture(scene)).bind(lambda text: write(scene.render, {"filepath": text})).map(lambda _: None)


def _refreshed(addon: Addon, file: Path | None = None) -> Outcome[None]:
    """Recomposes the path of each scene that has settings, except scenes no file keeps."""
    return ScenePaths.attachment.bound(addon).bind(
        lambda held: accumulated(_recomposed(addon, scene, file) for scene in bpy.data.scenes if held.stored(scene) and not scene.is_runtime_data).map(lambda _: None)
    )


def _changed(reference: IdReference[bpy.types.Scene], addon: Addon) -> Outcome[Option[str]]:
    return reference.resolve().bind(partial(_recomposed, addon)).map(lambda _: NOTHING)


# --- [COMMANDS]


@Operator.of(icon="ADD")
def output_take(call: Call) -> Outcome[OperatorResult]:
    """Set scene take past matching written files."""

    def taken(scene: bpy.types.Scene, path: OutputPath, settings: Outputs) -> Outcome[OperatorResult]:
        version = path.next_version(scene)
        return write(settings, {"version": version}).map(lambda _: Finished(reports=(("INFO", f"Version {version}"),)))

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: combined(ScenePaths.path(call.addon, scene), ScenePaths.attachment.read(call.addon, scene)).bind(partial(taken, scene)))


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
    """Output settings of every scene, which keep `render.filepath` to them, with their commands and panel.

    The panel shows the take, the folder, and the settings with their presets. `replace` and `step` edit File Output nodes, for a menu of the node editor.
    """

    key: ClassVar[Identifier] = "output_paths"

    attachment: ClassVar[Attachment[Outputs]] = Attachment(key="outputs", form=Outputs, owner=bpy.types.Scene, update=reconciling(bpy.types.Scene, _changed))
    prerequisites: ClassVar[tuple[Declaration, ...]] = (attachment,)
    take: ClassVar[Operator] = output_take
    folder: ClassVar[Operator] = output_folder
    replace: ClassVar[Operator[Replace]] = output_replace
    step: ClassVar[Operator[Bump]] = output_version
    panel: ClassVar[Panel] = Panel(key=key, items=(Button(take), Button(folder), Form(attachment, presets=Preset(key=key, decoder=msgspec.json.Decoder(Snapshot)))), default_closed=True)

    @classmethod
    def path(cls, addon: Addon, scene: bpy.types.Scene, /, *, day: datetime.date | None = None, file: Path | None = None) -> Outcome[OutputPath]:
        """Returns where a scene writes: the path kept with it, else what its settings state on a day and for a file, those of today and of the open file when `None`."""

        def stated(held: Outputs) -> Outcome[OutputPath]:
            return OutputPath.of(scene, held.template, variable=held.variable if held.use_variable else None, stem=held.stem, version=held.version, file=file, day=day)

        return OutputPath.read(scene, namespace=addon.manifest.id, file=file).bind(lambda kept: kept.map(Ok).default_with(lambda: cls.attachment.read(addon, scene).bind(stated)))

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Returns the commands and what recomposes the paths: a load, a save, and a renamed layer or folder."""
        with addon.scheduler.deferred(lambda: _refreshed(addon).map(lambda _: NOTHING)) as schedule:

            def queued() -> Outcome[None]:
                schedule()
                return Ok(None)

            yield (
                self.replace,
                self.step,
                self.take,
                self.folder,
                Handler(bpy.app.handlers.load_post, lambda _: _refreshed(addon)),
                Handler(bpy.app.handlers.save_pre, lambda path: _refreshed(addon, Path(path) if path else None)),
                Handler(bpy.app.handlers.save_post, lambda _: _refreshed(addon)),
                *(Subscription(owner, (key,), queued) for owner, key in ((bpy.types.ViewLayer, "name"), (bpy.types.Scene, "view_layers"), (bpy.types.PreferencesFilePaths, "render_output_directory"))),
            )


def path_version(addon: Addon, scene: bpy.types.Scene, /) -> int | None:
    """Returns the version in the path a scene renders to, `None` where its template has none or the add-on composes no paths."""
    return ScenePaths.path(addon, scene).to_option().filter(lambda held: NumberKey.VERSION in held.name.keys).map(lambda held: held.version).to_optional()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OutputPath", "ScenePaths"]
