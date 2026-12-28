"""Files a client receives of each finished render, one for every deliverable a file lists."""

from collections.abc import Callable, Generator, Mapping
from contextlib import nullcontext
from functools import cached_property, partial, reduce
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button, JobProgress
from rasm.addons.layout.forms import Form, properties
from rasm.addons.layout.items import Content, Layout
from rasm.addons.layout.properties import DataPath
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lists import UIList
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import property_definitions
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import BpyStruct, context_member, PropertyCollection
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import display_view
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Coding, Depth
from rasm.rasters.files.formats import Storage
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.records.fields import Identifier
from rasm.records.progress import continued
from rasm.render.capture.frames import CompletedRender, RenderOrigin, source_file
from rasm.render.capture.results import Queued, ResultRead
from rasm.render.delivery.exports import Encoding, IDLE, still
from rasm.render.paths.images import path_suffix
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render_jobs.outputs import Fields, NumberKey, Output, OutputName, TextKey

# --- [TYPES] ----------------------------------------------------------------------------


class Deliverable(msgspec.Struct, frozen=True, kw_only=True):
    """One file of a finished render: the display it is encoded for, its size, how it is stored, and the folder it goes below, counted from the output folder of its scene."""

    name: str
    suffix: str
    display: str
    folder: str = ""
    longest_side: int = 0
    storage: Storage = Storage(depth=Depth.UINT8, coding=Coding.BLUE_NOISE)

    def written(
        self, source: CompletedRender, path: Path, stamp: Mapping[str, str], /, *, formation: DisplayView | None = None, suffixes: Mapping[str, str] = MappingProxyType({})
    ) -> Outcome[tuple[Path, ...]]:
        """Writes the file, or one for each camera view of a stereo render, scene-linear light formed through `formation` where the render has no view of its own.

        Args:
            source: Render to write.
            path: File to write.
            stamp: Metadata of the file.
            formation: View that forms scene-linear light.
            suffixes: End of the file name of each camera view, its own name where none is given.

        Returns:
            Every file written, or the faults of those that were not.
        """

        def written(view: str | int) -> Outcome[Path]:
            target = Path(path_suffix(str(path), suffixes.get(view, f"_{view}"))) if isinstance(view, str) else path
            formed = still(source, self.display, formation=formation, camera_view=view, longest_side=self.longest_side)
            return formed.bind(lambda file: file.written(target, self.storage, stamp, source.config))

        return accumulated(map(written, source.views or (0,)))


class DeliverableSettings(Encoding):
    """One file of every delivered render."""

    name: Annotated[str, bpy.props.StringProperty(name="Name", description="Name of the deliverable, {pass} in the names of its files", default="Picture")]
    use: Annotated[bool, bpy.props.BoolProperty(name="Use", description="Write this deliverable", default=True)]
    folder: Annotated[
        str,
        bpy.props.StringProperty(name="Folder", description="Folder its files go below, from the output folder of the scene, so ../client is found on every machine of a queue", subtype="DIR_PATH"),
    ]

    def deliverable(self, scene: bpy.types.Scene) -> Outcome[Deliverable]:
        """Returns the deliverable, encoded for the scene's own display while none is chosen."""
        display = self.display or scene.display_settings.display_device
        return self.storage.map(lambda storage: Deliverable(name=self.name, suffix=self.writer.suffixes[0], display=display, folder=self.folder, longest_side=self.longest_side, storage=storage))


class DeliverySettings(bpy.types.PropertyGroup):
    """Deliverables of a file, where they go and whether the queue writes them."""

    deliverables: Annotated[PropertyCollection[DeliverableSettings], bpy.props.CollectionProperty(type=DeliverableSettings, name="Deliverables", description="Files written of each render")]
    active: Annotated[int, bpy.props.IntProperty(name="Active Deliverable", description="Deliverable shown for editing and proofed on screen", min=0, options={"HIDDEN"})]
    template: Annotated[
        str, bpy.props.StringProperty(name="Files", description="Path of each file under the output folder, {pass} the deliverable's name", default="{file}/v{version:3}/Delivery/{pass}/{camera}")
    ]
    deliver_queued: Annotated[bool, bpy.props.BoolProperty(name="Deliver Queued Renders", description="Write every deliverable as the queue finishes a frame", default=True)]


class FinishedPicture(msgspec.Struct, frozen=True, kw_only=True):
    """Render to deliver, opened when its turn comes, and what made it, which its file names take their scene, camera, version and frame from."""

    opened: Callable[[], Outcome[CompletedRender]]
    origin: RenderOrigin

    @property
    def fields(self) -> Fields:
        """Values of its file names. The scene fills in one nobody knows as the file is written."""
        texts = {TextKey.SCENE: self.origin.scene_name, TextKey.CAMERA: self.origin.camera_name}
        numbers = {NumberKey.VERSION: self.origin.version, NumberKey.FRAME: None if self.origin.sample is None else self.origin.sample.frame}
        return Fields(texts={key: text for key, text in texts.items() if text}, numbers={key: number for key, number in numbers.items() if number is not None})


DELIVERED: Final = Resource[list[Outcome[tuple[Path, ...]]]](made=lambda _addon: nullcontext([]), renewed=lambda _held: [])


class Delivery(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """List of deliverables in a file, with the commands and the queue reader writing them.

    Each source answers the renders to deliver: the one an editor shows, and the latest of every camera. `offered` holds deliverables a new list starts with, by name.
    """

    shown: Callable[[Addon, bpy.types.Context], Outcome[tuple[FinishedPicture, ...]]]
    latest: Callable[[Addon, bpy.types.Context], Outcome[tuple[FinishedPicture, ...]]]
    offered: Mapping[str, Mapping[str, Value]] = MappingProxyType({})
    key: ClassVar[Identifier] = "delivery"
    attachment: ClassVar[Attachment[DeliverySettings]] = Attachment(key=key, form=DeliverySettings, owner=bpy.types.WindowManager, text=True)

    # --- [WRITES]

    def settings(self, addon: Addon) -> Outcome[DeliverySettings]:
        """Returns the settings of the open file."""
        return self.attachment.read(addon, bpy.context)

    def proofed(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[Option[Deliverable]]:
        """Returns the active deliverable, absent while the list is empty."""

        def active(settings: DeliverySettings) -> Outcome[Option[Deliverable]]:
            held = settings.deliverables[settings.active] if settings.active < len(settings.deliverables) else None
            return Ok(NOTHING) if held is None else held.deliverable(scene).map(Some)

        return self.settings(addon).bind(active)

    def files(self, addon: Addon, pictures: tuple[FinishedPicture, ...], *, told: tuple[TextKey | NumberKey, ...] = ()) -> Outcome[tuple[Callable[[], Outcome[tuple[Path, ...]]], ...]]:
        """Returns one write per picture and used deliverable, every path and encoding settled before the first runs. It answers its file, or one for each camera view.

        No file is written over another. Camera and scene are added to a template under which two pictures would share one, and a deliverable whose name an earlier one of its format and folder has takes the next free number.

        Args:
            addon: Add-on holding the list.
            pictures: Renders to deliver.
            told: Fields added to a template that leaves them out, as other cameras or frames are delivered beside these.
        """

        def named(settings: DeliverySettings) -> Outcome[OutputName]:
            def whole(name: OutputName) -> Outcome[OutputName]:
                own = (TextKey.CAMERA, TextKey.SCENE)
                apart = len({tuple(picture.fields.texts.get(key) for key in own if key in name.keys) for picture in pictures}) == len(pictures)
                added = ("{frame:4}" if key is NumberKey.FRAME else f"{{{key}}}" for key in dict.fromkeys((*(() if apart else own), *told)) if key not in name.keys)
                return OutputName.of("/".join((settings.template, *added)))

            return OutputName.of(settings.template).bind(whole)

        def placed(rows: tuple[DeliverableSettings, ...], name: OutputName) -> Outcome[tuple[Callable[[], Outcome[tuple[Path, ...]]], ...]]:
            def titled(titles: tuple[tuple[str, str, str], ...], row: DeliverableSettings) -> tuple[tuple[str, str, str], ...]:
                taken = {title.casefold() for title, *place in titles if place == [row.format, row.folder]}
                free = (row.name, *(f"{row.name} {number}" for number in range(2, len(rows) + 1)))
                return (*titles, (next(title for title in free if title.casefold() not in taken), row.format, row.folder))

            return accumulated(
                scene_named(picture.fields).bind(lambda scene: combined(row.deliverable(scene), ScenePaths.path(addon, scene)).bind(partial(located, name, item, picture, scene)))
                for picture in pictures
                for row, (item, *_) in zip(rows, reduce(titled, rows, ()), strict=True)
            )

        def located(name: OutputName, item: str, picture: FinishedPicture, scene: bpy.types.Scene, deliverable: Deliverable, path: OutputPath) -> Outcome[Callable[[], Outcome[tuple[Path, ...]]]]:
            fields = Fields(texts={**path.fields.texts, **picture.fields.texts}, numbers={**path.fields.numbers, **picture.fields.numbers})
            layer, frame = fields.texts.get(TextKey.LAYER, scene.view_layers[0].name), fields.numbers.get(NumberKey.FRAME, scene.frame_current)
            view, suffixes = display_view(scene), {camera.name: camera.file_suffix for camera in scene.render.views}
            return (
                msgspec.structs
                .replace(path.under(path.base / deliverable.folder), name=name, fields=fields)
                .file(layer, Output.PREVIEW, frame, item=item, suffix=deliverable.suffix)
                .map(lambda target: lambda: picture.opened().bind(lambda source: deliverable.written(source, target, addon.manifest.stamp, formation=view, suffixes=suffixes)))
            )

        return self.settings(addon).bind(lambda settings: named(settings).bind(partial(placed, tuple(row for row in settings.deliverables if row.use))))

    def queued(self, addon: Addon, scene: bpy.types.Scene, _config: PyOpenColorIO.Config) -> Outcome[Callable[[CompletedRender], Outcome[None]]]:
        """Prepares the files of a frame a render queue finishes, none for a render someone started here or with queued delivery off."""
        origin, told = RenderOrigin.of(scene), (TextKey.CAMERA, *((NumberKey.FRAME,) if scene.frame_start != scene.frame_end else ()))

        def delivered(source: CompletedRender) -> Outcome[None]:
            return self.files(addon, (FinishedPicture(opened=lambda: Ok(source), origin=origin),), told=told).bind(lambda files: accumulated(file() for file in files)).map(lambda _: None)

        return combined(self.settings(addon), source_file(addon.manifest.id).read(scene)).map(
            lambda settings, copied: delivered if settings.deliver_queued and copied.is_some() else lambda _source: Ok(None)
        )

    # --- [COMMANDS]

    @cached_property
    def delivering(self) -> tuple[Operator, Operator]:
        """Commands writing the deliverables of the render on screen, and of the latest render of every camera."""

        def deliver_render(call: Call) -> Generator[float, None, Outcome[OperatorResult]]:
            """Write every deliverable of the render on screen."""
            return (yield from delivered(self.shown, call))

        def deliver_cameras(call: Call) -> Generator[float, None, Outcome[OperatorResult]]:
            """Write every deliverable of each camera's latest render."""
            return (yield from delivered(self.latest, call))

        def delivered(source: Callable[[Addon, bpy.types.Context], Outcome[tuple[FinishedPicture, ...]]], call: Call) -> Generator[float, None, Outcome[OperatorResult]]:
            files = source(call.addon, call.context).bind(partial(self.files, call.addon))
            return (yield from continued(files.filter_with(bool, lambda _: Fault.of(Reason.ABSENT, "Delivery", member="deliverable in use")), partial(written, call.addon)))

        def written(addon: Addon, files: tuple[Callable[[], Outcome[tuple[Path, ...]]], ...]) -> Generator[float, None, Outcome[OperatorResult]]:
            yield 0.0
            answers = DELIVERED[addon]
            answers.clear()
            for count, file in enumerate(files, 1):
                answers.append(file())
                yield count / len(files)
            return Finished.of(answers, reports=(("INFO", f"{_counted(answers)} files written"),))

        command = Operator.of(icon="EXPORT", condition=IDLE, options=frozenset())
        return command(deliver_render), command(deliver_cameras)

    @cached_property
    def opening(self) -> Operator:
        """Command showing the last delivery in the file browser of the system."""

        def open_delivery(call: Call) -> Outcome[OperatorResult]:
            """Open the folder of the last delivery."""
            folder = option.of_optional(next((path.parent for answer in DELIVERED[call.addon] for path in answer.default_value(())), None))
            return present("Delivery", "written file", folder).bind(lambda held: call_operator(bpy.ops.wm.path_open, {"filepath": str(held)})).map(lambda _: Finished())

        return Operator.of(icon="FILE_FOLDER", options=frozenset())(open_delivery)

    @cached_property
    def starting(self) -> Operator:
        """Command filling an empty list with the offered deliverables."""

        def add_deliverables(call: Call) -> Outcome[OperatorResult]:
            """Start the list with deliverables to change."""

            def added(settings: DeliverySettings) -> Outcome[OperatorResult]:
                return accumulated(write(settings.deliverables.add(), {"name": name, **values}) for name, values in self.offered.items()).map(lambda _: Finished())

            return self.settings(call.addon).bind(added)

        return Operator.of(icon="ADD")(add_deliverables)

    # --- [PANELS]

    @property
    def panel(self) -> Panel:
        """List of deliverables with the format of the active one, and the buttons writing them."""
        shown, cameras = self.delivering
        return Panel(
            key=self.key,
            title="Deliver",
            items=(
                Form(self.attachment, controls={"deliverables": self._listed}),
                Layout.row(Button(shown, text="Deliver"), Button(cameras, text="All Cameras"), align=True),
                JobProgress(),
                Layout(self.draw_status, prerequisites=(DELIVERED, self.opening)),
            ),
        )

    def _listed(self, path: DataPath) -> Content:
        definition = property_definitions(path.root.form if isinstance(path.root, Attachment) else path.root)[path.path]
        row = held if isinstance(held := definition.keywords["type"], type) and issubclass(held, DeliverableSettings) else DeliverableSettings
        listed = UIList(
            key="deliverables",
            collection=path,
            active=DataPath(path.root, "active"),
            cells=properties(row, "use", text=""),
            empty=(Button(self.starting, text=f"Add {' and '.join(self.offered)}"),) if self.offered else (),
            rows=3,
        )
        packing = Panel(key="deliverable_compression", title="Compression", switch=DataPath(row, "use_compression"), items=properties(row, "compression", "quality"), default_closed=True)
        encoding = Panel(
            key="deliverable_format", title="Format", data=listed.selected, items=(*properties(row, "folder", "format", "depth", "display", "longest_side", "use_dither"), packing), default_closed=True
        )
        return Layout(listed, encoding)

    def draw_status(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        """Draws how many files the last delivery wrote, and why it refused the others."""
        answers = DELIVERED[addon]
        if count := _counted(answers):
            Button(self.opening, text=f"{count} files written").draw(layout, context, addon)
        for fault in accumulated(answers).swap().default_value(()):
            layout.label_multiline(text=fault.message, translate=False, icon="ERROR")

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the list, the paths its files go to and what the last delivery wrote."""
        return (self.attachment, ScenePaths.attachment, DELIVERED)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the commands, and the reader that delivers what a queue renders."""
        return (*self.delivering, self.opening, self.starting, ResultRead(capture=partial(self.queued, addon), queued=Queued.FRAMES))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _counted(answers: list[Outcome[tuple[Path, ...]]], /) -> int:
    return sum(len(answer.default_value(())) for answer in answers)


def scene_named(fields: Fields, /) -> Outcome[bpy.types.Scene]:
    """Returns the scene a picture names while the file has it, and the active one for a picture of another file."""
    held = option.of_optional(fields.texts.get(TextKey.SCENE)).bind(lambda name: option.of_optional(bpy.data.scenes.get(name)))
    return held.map(Ok).default_with(lambda: context_member(bpy.context, bpy.types.Scene))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Deliverable", "Delivery", "FinishedPicture"]
