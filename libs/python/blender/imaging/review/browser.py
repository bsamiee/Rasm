"""Renders and files browsed in the Image Editor, one compared with another, and every version of a frame measured against a reference."""

from collections.abc import Callable, Generator, Mapping
from contextlib import nullcontext
import csv
from enum import auto, Enum
from functools import cached_property, partial
import io
from itertools import chain
import math
import os
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Some
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.icons import Icon, PREVIEWS
from rasm.addons.layout.buttons import Button, JobProgress
from rasm.addons.layout.forms import properties
from rasm.addons.layout.items import Label, Layout
from rasm.addons.layout.properties import DataPath, icon_view, Property
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import OpenFolder
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult, Report
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.image_editor import draw_masks, image_editors, show_image, shown_image
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.addons.theme import Color, display_color, Metrics
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.enums import enum_items, EnumItem, items_or_none
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.rasters.analysis.comparison import Comparison, Metric, perceptual_difference, Severity, Threshold
from rasm.rasters.color.processors import converted
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth, rgba, unassociated
from rasm.rasters.files.documents import Document, PixelLayer
from rasm.rasters.files.formats import Format
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.records.files import atomic_write, make_folder
from rasm.records.iterables import grouped
from rasm.records.progress import continued
from rasm.render.capture.results import RENDERS
from rasm.render.previews.feeds import PictureFeed
from rasm.review.comparison import Captioned, ComparisonSettings, ImageComparison
from rasm.review.frames import Frame, Frames, FrameSource, PackedPicture, Picture, PictureFile, Place, Plane
from rasm.review.history import HISTORY
from rasm.review.stored_renders import StoredRender

# --- [VALUES] ---------------------------------------------------------------------------

GRADES: Final[Mapping[Severity, Icon]] = MappingProxyType({Severity.PASS: "CHECKMARK", Severity.ADVISORY: "INFO", Severity.UNMEASURED: "QUESTION", Severity.REFUSE: "ERROR"})

# --- [TYPES] ----------------------------------------------------------------------------


class Baseline(Enum):
    """Picture drawn as before frame: the last render the shown one's camera made before it, a stored render someone picks, a file on disk, or the shown render ahead of its compositor effects."""

    PREVIOUS_RENDER = auto()
    STORED_RENDER = auto()
    REFERENCE = auto()
    VIEW_LAYER = auto()


class Browsing(bpy.types.PropertyGroup):
    """History browser of one window manager: what the before frame shows, the stored render or file picked for it, the difference tint, and the files compared with it beside the renders."""

    baseline: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Before Frame", description="Last render of this camera, a stored render, a file on disk, or the shown render's view layer ahead of scene effects", items=enum_items(Baseline)
        ),
    ]
    picked: Annotated[str, bpy.props.StringProperty(name="Stored Render", description="Key of the stored render picked as before frame", options={"HIDDEN"})]
    shown: Annotated[str, bpy.props.EnumProperty(name="Before", description="Stored render drawn as before frame", items=())]
    reference: Annotated[str, bpy.props.StringProperty(name="Reference", description="Picture file to compare with, such as the one a client sent", subtype="FILE_PATH")]
    difference: Annotated[bool, bpy.props.BoolProperty(name="Difference", description="Tint pixels by perceived difference from the before frame")]
    files: Annotated[
        str, bpy.props.StringProperty(name="Files", description="Versions on disk to compare beside the renders: a folder, or a path with wildcards such as //v*/hero.exr", subtype="FILE_PATH")
    ]


class Finding(bpy.types.PropertyGroup):
    """Stored render a search finds."""

    render: Annotated[str, bpy.props.EnumProperty(name="Render", description="Stored render to compare with", items=())]


class Noting(bpy.types.PropertyGroup):
    """Note on a stored render."""

    note: Annotated[str, bpy.props.StringProperty(name="Note", description="Stored render note")]


class Opening(bpy.types.PropertyGroup):
    """Render or compared version to open."""

    rank: Annotated[
        int, bpy.props.IntProperty(name="Rank", description="Place of a compared version, from 1 for the one that differs most. 0 opens the chosen stored render", min=0, options={"SKIP_SAVE"})
    ]


class ViewedPicture(msgspec.Struct, frozen=True, kw_only=True):
    """One side of a comparison: a picture, the view that forms its light, and whether its effects are in it."""

    source: FrameSource
    view: DisplayView
    effects: bool = True

    def formed(self, frame: Frame, /) -> Outcome[ImageFile]:
        """Forms the picture for the display. Colors of a file made for one stay as they are, whatever view forms the light beside them."""
        plain = Ok(self.view) if frame.light else DisplayView.for_encoding(frame.config, self.view.display).map(lambda found: found.map(fst).default_value(self.view))
        return plain.bind(lambda view: frame.shown(view, effects=self.effects))


class Version(msgspec.Struct, frozen=True, kw_only=True):
    """Picture measured against a reference: how far each measure is off and how that grades, the share of the frame that changed visibly in percent, and where most of it lies."""

    name: str
    before: ViewedPicture
    after: ViewedPicture
    light: bool
    measures: Mapping[Metric, float]
    severity: Severity
    changed: float
    region: Rectangle | None

    @classmethod
    def of(cls, name: str, before: ViewedPicture, after: ViewedPicture, comparison: Comparison, /, *, light: bool, gates: tuple[Threshold, ...], visible: float) -> Self:
        """Grades a comparison, a pixel counting as changed from a `visible` difference between 0 and 1."""
        seen = comparison.perceptual[..., 0] > visible

        def middle(counts: NDArray[numpy.intp]) -> tuple[float, float]:
            total = numpy.cumsum(counts)
            first, last = numpy.searchsorted(total, (0.025 * total[-1], 0.975 * total[-1])).tolist()
            return first / counts.size, (last + 1) / counts.size

        def boxed() -> Rectangle:
            (left, right), (upper, lower) = middle(seen.sum(axis=0)), middle(seen.sum(axis=1))
            return Rectangle(left=left, bottom=1.0 - lower, right=right, top=1.0 - upper)

        grade, share, region = comparison.severity(gates), 100.0 * float(seen.mean()), boxed() if seen.any() else None
        return cls(name=name, before=before, after=after, light=light, measures=comparison.measures, severity=grade, changed=share, region=region)

    @property
    def summary(self) -> str:
        """How much changed, and where."""
        box = self.region
        where = "" if box is None else f", {box.left:.0%} to {box.right:.0%} across and {box.bottom:.0%} to {box.top:.0%} up"
        return f"{self.changed:.1f}% changed, FLIP {self.measures[Metric.FLIP]:.3g}{where}"


class HistoryBrowser(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Browses stored renders and compares the picture an Image Editor shows with an earlier one or a file, for each window manager.

    `view` shows a picture ahead of its effects. `limit` is how many bytes of before frames stay once no editor shows them. `follow_scene` keeps editors on the latest render of the scene in their window.
    The tint of what changed is measured with the longer side at `tint` pixels, while the commands take every pixel. They grade by `gates`, and count a pixel as changed from a `visible` difference between 0 and 1.
    """

    icon: Icon
    frames: Frames
    view: Callable[[Addon, bpy.types.Scene], Outcome[DisplayView]] = lambda _addon, scene: Ok(display_view(scene))
    follow_scene: bool = False
    limit: int = 1 << 30
    tint: int = 2048
    visible: float = 0.1
    mark: Color = (1.0, 0.0, 0.25, 1.0)
    gates: tuple[Threshold, ...] = (
        Threshold(metric=Metric.PSNR, advisory=35.0, refuse=30.0),
        Threshold(metric=Metric.NRMSE, advisory=0.05, refuse=0.10),
        Threshold(metric=Metric.SSIM, advisory=0.98, refuse=0.95),
    )

    # --- [BROWSING]

    @cached_property
    def browsing(self) -> Attachment[Browsing]:
        """Browser of each window manager, whose gallery picks a stored render."""

        def chosen(addon: Addon) -> int:
            return self.chosen(addon, bpy.context).map(lambda render: HISTORY[addon].item(render.key)).default_value(0)

        def pick(addon: Addon, owner: Browsing, value: int) -> None:
            history = HISTORY[addon]
            owner.picked = next((render.key.hex() for render in history.stored.renders if history.item(render.key) == value), owner.picked)
            owner.baseline = Baseline.STORED_RENDER.name

        def gallery(addon: Addon) -> Mapping[str, PropertyCallbacks[Browsing]]:
            items = partial(self.listed, addon, lambda render: render.title)
            return {"shown": PropertyCallbacks[Browsing](items=lambda _owner, _context: items(), get=lambda _owner: chosen(addon), set=partial(pick, addon))}

        return Attachment(key="history", form=Browsing, owner=bpy.types.WindowManager, callbacks=gallery)

    @staticmethod
    def listed(addon: Addon, name: Callable[[StoredRender], str]) -> tuple[EnumItem[int] | EnumItem, *tuple[EnumItem[int] | EnumItem, ...]]:
        """Items of the stored renders newest first under their pictures, the `NONE` item while none is stored."""
        history, previews = HISTORY[addon], PREVIEWS[addon]
        return items_or_none(
            tuple(
                (key, name(render), render.summary, previews.get(key).map(lambda preview: preview.icon_id).default_value(0), history.item(render.key))
                for render in history.stored.renders
                for key in (render.key.hex(),)
            )
        )

    def chosen(self, addon: Addon, context: bpy.types.Context) -> Outcome[StoredRender]:
        """Returns the stored render the gallery shows and every command on one reads: the last of the shown one's camera before it, or the picked one."""
        history = HISTORY[addon]

        def found(browser: Browsing) -> Outcome[StoredRender]:
            previous = history.shown(context).bind(history.stored.before)
            picked = option.of_optional(next((render for render in history.stored.renders if render.key.hex() == browser.picked), None))
            match Baseline[browser.baseline]:
                case Baseline.PREVIOUS_RENDER:
                    render, member = previous, "earlier render from this camera"
                case Baseline.STORED_RENDER:
                    render, member = picked, "picked render"
                case Baseline.VIEW_LAYER | Baseline.REFERENCE:
                    render, member = picked.or_else(previous), "render to compare with"
            return present("Render history", member, render)

        return self.browsing.read(addon, context).bind(found)

    def described(self, addon: Addon, context: bpy.types.Context) -> tuple[str, ...]:
        """Returns when the chosen render was made and its note, or why there is none."""
        return self.chosen(addon, context).map(lambda render: tuple(filter(None, (render.made, render.note)))).default_with(lambda faults: tuple(fault.message for fault in faults))

    # --- [COMPARING]

    def earlier(self, addon: Addon, context: bpy.types.Context, shown: tuple[FrameSource, Frame] | None, /) -> Outcome[ViewedPicture]:
        """Finds what the picture an editor shows is compared with. It takes the editor's view beside light, and the scene's beside the colors of a file or no picture."""

        def viewed(picture: Picture) -> Outcome[ViewedPicture]:
            view = self.frames.view(context) if shown is not None and shown[1].light else context_member(context, bpy.types.Scene).map(display_view)
            return combined(FrameSource.of(picture, 0 if shown is None else shown[0].view), view).map(lambda source, held: ViewedPicture(source=source, view=held))

        def against(browser: Browsing) -> Outcome[ViewedPicture]:
            match Baseline[browser.baseline], shown:
                case Baseline.VIEW_LAYER, (source, _):
                    return context_member(context, bpy.types.Scene).bind(partial(self.view, addon)).map(lambda view: ViewedPicture(source=source, view=view, effects=False))
                case Baseline.VIEW_LAYER, _:
                    return Error(Fault.of(Reason.ABSENT, context.space_data, member="a render or image file"))
                case Baseline.REFERENCE, _:
                    stated = present("Comparison", "reference file", browser.reference or None)
                    return stated.bind(lambda path: PictureFile.of(Path(bpy.path.abspath(path)))).bind(viewed)
                case _:
                    return self.chosen(addon, context).bind(lambda render: viewed(render.key))

        return self.browsing.read(addon, context).bind(against)

    @cached_property
    def pictures(self) -> PictureFeed[Place, ViewedPicture, Plane]:
        """Before frames in display colors, where a screen compares, with the one the next render of a scene is watched beside, as none is made while Blender renders."""

        def asked(addon: Addon, editor: bpy.types.Context, source: FrameSource, frame: Frame) -> Outcome[ViewedPicture | None]:
            compares = self.compare.compared(addon, editor).map(Option.is_some)
            return compares.bind(lambda on: _unless_absent(self.earlier(addon, editor, (source, frame))) if on else Ok(None))

        def coming(addon: Addon, editor: bpy.types.Context, source: FrameSource, frame: Frame) -> Outcome[ViewedPicture | None]:
            def beside(on: Option[ComparisonSettings], browser: Browsing) -> Outcome[ViewedPicture | None]:
                if on.is_none() or Baseline[browser.baseline] in {Baseline.STORED_RENDER, Baseline.REFERENCE}:
                    return asked(addon, editor, source, frame)
                return self.frames.view(editor).map(lambda view: ViewedPicture(source=source, view=view))

            return combined(self.compare.compared(addon, editor), self.browsing.read(addon, editor)).bind(beside)

        def formed(addon: Addon, picture: ViewedPicture) -> Outcome[Plane]:
            return self.frames.read(addon, picture.source).bind(picture.formed).map(lambda file: Plane(rgba(file.pixels)))

        def wanted(addon: Addon, context: bpy.types.Context) -> Outcome[Mapping[Place, ViewedPicture]]:
            renders = upcoming.wanted(addon, context).map(lambda found: {(scene, None, 0, eye): request for (scene, image, _, eye), request in found.items() if image is None})
            return combined(renders, shown.wanted(addon, context)).map(lambda later, now: {**later, **now})

        shown = self.frames.feed(asked, formed, limit=self.limit, size=lambda plane: plane.rows.nbytes, follows=(lambda addon: HISTORY[addon].changed,))
        upcoming = self.frames.feed(coming, formed)
        return msgspec.structs.replace(shown, wanted=wanted)

    @cached_property
    def changes(self) -> PictureFeed[Place, tuple[ViewedPicture, ViewedPicture], Plane]:
        """How visible the change from the before frame is in each pixel, where the browser tints it."""

        def asked(addon: Addon, editor: bpy.types.Context, source: FrameSource, frame: Frame) -> Outcome[tuple[ViewedPicture, ViewedPicture] | None]:
            def pair() -> Outcome[tuple[ViewedPicture, ViewedPicture]]:
                return combined(self.earlier(addon, editor, (source, frame)), self.frames.view(editor)).map(lambda before, view: (before, ViewedPicture(source=source, view=view)))

            return self.browsing.read(addon, editor).bind(lambda browser: _unless_absent(pair()) if browser.difference else Ok(None))

        def seen(addon: Addon, pair: tuple[ViewedPicture, ViewedPicture]) -> Outcome[Plane]:
            frames = accumulated(self.frames.read(addon, side.source) for side in pair)
            return frames.bind(lambda held: _compared((held[0], pair[0]), (held[1], pair[1]), perceptual_difference, limit=self.tint)).map(lambda found: Plane(found[..., 0]))

        return self.frames.feed(asked, seen, follows=(lambda addon: HISTORY[addon].changed,))

    def before(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[Captioned]]:
        """Returns the before frame of the editor's picture once it is ready, with its own name and that of the shown picture."""
        history, place = HISTORY[addon], self.frames.place(addon, context)

        def named(picture: ViewedPicture) -> str:
            match picture.source.picture:
                case _ if not picture.effects:
                    return "Before effects"
                case PictureFile(path=path):
                    return path.name
                case key:
                    return next((render.title for render in history.stored.renders if render.key == key), "Removed render")

        match place.bind(partial(self.pictures.asked, addon)), self.frames.made(self.pictures, addon, context), shown_image(context.space_data):
            case Some(picture), Some(plane), Some(image):
                shown = history.shown(context).map(lambda render: render.title).default_value(image.name)
                return plane.texture.map(lambda texture: Some((texture, (named(picture), shown))))
            case _:
                return Ok(NOTHING)

    def difference(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[tuple[gpu.types.GPUTexture, Color], ...]]]:
        """Returns the tint of what changed in the theme's error text color, once it is measured."""
        tint = display_color(Metrics.read(context).theme.info.info_error_text)
        ready = self.frames.made(self.changes, addon, context)
        return ready.map(lambda plane: plane.texture.map(lambda texture: Some(((texture, tint),)))).default_value(Ok(NOTHING))

    @cached_property
    def compare(self) -> ImageComparison:
        """Before frame over the shown picture."""
        return ImageComparison(
            key=f"{self.browsing.key}_compare",
            icon=self.icon,
            read=self.before,
            kinds=("IMAGE", "MULTILAYER", "RENDER_RESULT"),
            triggers=lambda addon: (self.pictures.changed(addon), HISTORY[addon].changed),
        )

    # --- [MEASURING]

    def measured(self, name: str, before: tuple[Frame, ViewedPicture], after: tuple[Frame, ViewedPicture], /) -> Outcome[Version]:
        """Measures every pixel of a picture against another."""
        graded = partial(Version.of, name, before[1], after[1], light=after[0].light, gates=self.gates, visible=self.visible)
        return _compared(before, after, partial(Comparison.of, data_range=1.0)).map(graded)

    def measure_difference(self, call: Call) -> Outcome[OperatorResult]:
        """Grade every pixel of the shown picture against its before frame."""
        addon, context = call.addon, call.context

        def reported(version: Version) -> Finished:
            measures = (("INFO", f"{metric.name} {value:.4g}") for metric, value in version.measures.items())
            return Finished(reports=(*measures, ("INFO", version.summary), ("INFO", f"{Severity.__name__} {version.severity.name.lower()}")))

        def paired(shown: tuple[FrameSource, Frame]) -> Outcome[Version]:
            def against(before: ViewedPicture, view: DisplayView) -> Outcome[Version]:
                after = shown[1], ViewedPicture(source=shown[0], view=view)
                return self.frames.read(addon, before.source).bind(lambda frame: self.measured("Shown picture", (frame, before), after))

            return combined(self.earlier(addon, context, shown), self.frames.view(context)).bind(against)

        return self._on_screen(addon, context).bind(paired).map(reported)

    def _on_screen(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[tuple[FrameSource, Frame]]:
        found = self.frames.source(addon, context).bind(lambda held: present(context.space_data, "a render or image file", held))
        return found.bind(lambda held: self.frames.read(addon, held[1]).map(lambda frame: (held[1], frame)))

    # --- [VERSIONS]

    def versions(self, addon: Addon, context: bpy.types.Context) -> Outcome[tuple[tuple[str, Picture], ...]]:
        """Names every picture to compare: the renders the scene's camera made of its frame, in the history or a slot alone, then the files."""
        files = self.browsing.read(addon, context).bind(lambda browser: _files(browser.files))
        found = combined(context_member(context, bpy.types.Scene).map(HISTORY[addon].versions), files).map(lambda renders, held: (*renders, *held))
        return found.bind(lambda named: present("Comparison", "render of this frame or file to compare", named or None))

    def compare_versions(self, call: Call) -> Generator[float, None, Outcome[OperatorResult]]:
        """Measure every render of this frame and every listed file against the before frame."""
        addon, context, answers = call.addon, call.context, VERSIONS[call.addon]

        def against(browser: Browsing) -> Outcome[ViewedPicture]:
            shown = self._on_screen(addon, context) if browser.baseline == Baseline.VIEW_LAYER.name else Ok(None)
            return shown.bind(partial(self.earlier, addon, context))

        def compared(request: tuple[tuple[Frame, ViewedPicture], tuple[tuple[str, Picture], ...], DisplayView]) -> Generator[float, None, Outcome[OperatorResult]]:
            before, found, view = request
            pictures = tuple(pair for pair in found if not before[1].effects or pair[1] != before[1].source.picture)

            def one(name: str, picture: Picture) -> Outcome[Version]:
                source = FrameSource.of(picture)
                read = source.bind(lambda held: self.frames.read(addon, held, codes=False).map(lambda frame: (frame, ViewedPicture(source=held, view=view))))
                return read.bind(lambda after: self.measured(name, before, after))

            answers.clear()
            for count, picture in enumerate(pictures, 1):
                answers.append(one(*picture))
                yield count / len(pictures)
            shares = tuple(version.changed for version in self.ranked(addon))
            return Finished.of(answers, reports=(("INFO", f"{sum(share > 0.0 for share in shares)} of {len(shares)} versions changed visibly"),))

        reference = self.browsing.read(addon, context).bind(against).bind(lambda held: self.frames.read(addon, held.source, codes=False).map(lambda frame: (frame, held)))
        request = combined(reference, self.versions(addon, context), context_member(context, bpy.types.Scene).map(display_view)).outcome
        return (yield from continued(request, compared))

    def export_versions(self, call: Call) -> Generator[float, None, Outcome[OperatorResult]]:
        """Write each compared version over its reference with the difference on top, as layered TIFF, and a table of what changed."""
        addon, folder, scene = call.addon, call.paths[0], context_member(call.context, bpy.types.Scene)

        def written(request: tuple[bpy.types.Scene, tuple[Version, ...]]) -> Generator[float, None, Outcome[OperatorResult]]:
            density, versions = request[0].render.ppm_factor / request[0].render.ppm_base, request[1]
            names = tuple(f"{rank:02} {bpy.path.clean_name(version.name)}.tif" for rank, version in enumerate(versions, 1))
            reference = self.frames.read(addon, versions[0].before.source, codes=False)

            def one(version: Version, path: Path) -> Outcome[Path]:
                frames, layered = combined(reference, self.frames.read(addon, version.after.source, codes=False)), partial(_layered, path, version, self.mark, density)
                return frames.bind(lambda before, after: _compared((before, version.before), (after, version.after), layered))

            paths = list[Outcome[Path]]()
            for name, version in zip(names, versions, strict=True):
                paths.append(one(version, folder / name))
                yield len(paths) / (len(versions) + 1)
            paths.append(atomic_write(folder / "differences.csv", _table(names, versions)))
            return Finished.of(paths, reports=(("INFO", f"Wrote {sum(path.is_ok() for path in paths)} files to {folder}"),))

        ready = present("Comparison", "compared version", self.ranked(addon) or None)
        return (yield from continued(combined(scene, ready).outcome, written))

    @staticmethod
    def ranked(addon: Addon, /) -> tuple[Version, ...]:
        """Returns the versions measured last, those that differ most first."""
        return tuple(sorted((version for answer in VERSIONS[addon] for version in answer.to_option().to_list()), key=lambda version: version.measures[Metric.FLIP], reverse=True))

    def draw_versions(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        """Lists the versions with how much of each changed, a button opening each, and why the others were refused."""
        for rank, version in enumerate(self.ranked(addon), 1):
            row = layout.split(factor=0.7, align=True)
            Button(OperatorCall(self.opening, {"rank": rank}), text=version.name, translate=False, icon=GRADES[version.severity]).draw(row, context, addon)
            row.label(text=f"{version.changed:.1f}%", translate=False)
        for fault in accumulated(VERSIONS[addon]).swap().default_value(()):
            layout.label_multiline(text=fault.message, translate=False, icon="ERROR")

    # --- [COMMANDS]

    def open_render(self, call: Call[Opening]) -> Outcome[OperatorResult]:
        """Show the stored render, or a compared version with what changed in it, in the image editor."""
        addon, context, history = call.addon, call.context, HISTORY[call.addon]

        def opened(version: Version) -> Outcome[bpy.types.Image]:
            match version.after.source.picture:
                case PictureFile(path=path):
                    return load_image(path, ImageSettings(use_view_as_render=version.light)).bind(partial(show_image, context))
                case PackedPicture(image=image):
                    return image.resolve().bind(partial(show_image, context))
                case int(number):
                    return _open_slot(addon, context, number)
                case key:
                    render = present("Render history", "that render", history.stored.get(key))
                    return render.bind(partial(history.show, context))

        def tinted(version: Version) -> Outcome[bpy.types.Image]:
            return self.browsing.read(addon, context).bind(lambda browser: write(browser, {"difference": True})).bind(lambda _: opened(version))

        match call.properties.rank, self.ranked(addon):
            case 0, _:
                image = self.chosen(addon, context).bind(partial(history.show, context))
            case rank, ranked if rank <= len(ranked):
                image = tinted(ranked[rank - 1])
            case rank, _:
                image = Error(Fault.of(Reason.ABSENT, "Comparison", rank, member="compared version"))
        return image.map(lambda held: Finished(reports=(("INFO", f"Showing {held.name}"),)))

    def restore_settings(self, call: Call) -> Outcome[OperatorResult]:
        """Apply stored settings to scene."""

        def restored(snapshot: Snapshot, scene: bpy.types.Scene) -> Outcome[OperatorResult]:
            applied = snapshot.apply(scene)
            return Finished.of(applied, unchanged="Scene settings match stored render", reports=(("INFO", f"Restored {len(applied.written)} settings, {len(applied.skipped)} skipped"),))

        return combined(self._settings(call), context_member(call.context, bpy.types.Scene)).bind(restored)

    def compare_settings(self, call: Call) -> Outcome[OperatorResult]:
        """Report settings changed since stored render."""

        def noted(stored: Snapshot, live: Snapshot) -> tuple[Report, ...]:
            paths = (path for path in dict.fromkeys((*stored.values, *live.values)) if stored.values.get(path) != live.values.get(path))
            changed = grouped((path.rpartition(".")[::2]) for path in paths)
            return tuple(("INFO", f"{owner or 'Scene'} changed {', '.join(names)}") for owner, names in changed.items()) or (("INFO", "Settings match stored render"),)

        live = context_member(call.context, bpy.types.Scene).bind(lambda scene: Snapshot.capture(scene, owned=call.addon.owns))
        return combined(self._settings(call), live).map(lambda stored, held: Finished(reports=noted(stored, held)))

    def _settings(self, call: Call, /) -> Outcome[Snapshot]:
        return self.chosen(call.addon, call.context).bind(lambda render: HISTORY[call.addon].stored.files(render.key).settings.read())

    def find_render(self, call: Call[Finding]) -> Outcome[OperatorResult]:
        """Find a stored render by note, scene, camera, frame, engine, size, date or file, and compare with it."""
        found = {"picked": call.properties.render, "baseline": Baseline.STORED_RENDER.name}
        return self.browsing.read(call.addon, call.context).bind(lambda browser: write(browser, found)).map(lambda _: Finished())

    def edit_note(self, call: Call[Noting]) -> Outcome[OperatorResult]:
        """Write stored render note. A render with a note is never removed to make room."""
        return self.chosen(call.addon, call.context).bind(lambda render: HISTORY[call.addon].stored.annotate(render.key, call.properties.note)).map(lambda _: Finished())

    def noted(self, call: Call[Noting], _event: bpy.types.Event) -> Mapping[str, Value]:
        """Seeds the note popup with the chosen render's note."""
        return self.chosen(call.addon, call.context).map(lambda render: {"note": render.note}).default_value({})

    def remove_render(self, call: Call) -> Outcome[OperatorResult]:
        """Delete stored render and files."""
        return self.chosen(call.addon, call.context).bind(lambda render: HISTORY[call.addon].stored.remove((render.key,)).map(lambda _: Finished(reports=(("INFO", f"Removed {render.title}"),))))

    @staticmethod
    def clear_history(call: Call) -> Outcome[OperatorResult]:
        """Delete every stored render, and every other file in the history folder."""
        return HISTORY[call.addon].stored.clear().map(lambda freed: Finished(reports=(("INFO", f"Freed {freed / 10**6:,.0f} MB"),)))

    @staticmethod
    def clearing(call: Call) -> Outcome[str]:
        """Asks before every stored render goes, those with a note included."""
        renders = HISTORY[call.addon].stored.renders
        return Ok(f"Delete {len(renders)} stored renders, {sum(bool(render.note) for render in renders)} of them with a note?")

    @staticmethod
    def open_history_folder(call: Call) -> Outcome[OperatorResult]:
        """Open stored render folder."""
        return make_folder(HISTORY[call.addon].stored.folder).bind(lambda folder: call_operator(bpy.ops.wm.path_open, {"filepath": str(folder)})).map(lambda _: Finished())

    @cached_property
    def opening(self) -> Operator[Opening]:
        """Command showing the chosen render or a compared version."""

        def describe(call: Call[Opening]) -> str:
            return "Show this version in the image editor, and tint what changed" if call.properties.rank else "Show the stored render in the image editor"

        return Operator.of(Opening, options=frozenset(), describe=describe)(self.open_render)

    @cached_property
    def commands(self) -> tuple[tuple[Operator | Operator[Noting] | Operator[Finding] | Operator[Opening], ...], ...]:
        """History actions in the order shared by registration and the panel."""
        direct = Operator.of(options=frozenset())
        finding = Operator.of(
            Finding,
            invoke=Popup.search(),
            icon="VIEWZOOM",
            options=frozenset(),
            callbacks=lambda addon: {"render": PropertyCallbacks[Finding](items=lambda _owner, _context: self.listed(addon, lambda render: render.summary))},
        )
        return (
            (finding(self.find_render),),
            (Operator.of()(self.restore_settings), direct(self.compare_settings), self.opening),
            (direct(self.measure_difference), Operator.of(Noting, invoke=Popup.dialog(), seed=self.noted, options=frozenset())(self.edit_note)),
            (
                direct(self.remove_render),
                Operator.of(invoke=Popup.confirm(confirm_text="Clear", icon="WARNING", message=self.clearing), options=frozenset())(self.clear_history),
                Operator.of(icon="FILE_FOLDER", options=frozenset())(self.open_history_folder),
            ),
        )

    @cached_property
    def batches(self) -> tuple[Operator, Operator]:
        """Commands measuring every version, and exporting them with the difference."""
        return Operator.of(icon="ARROW_LEFTRIGHT", options=frozenset())(self.compare_versions), Operator.of(icon="EXPORT", options=frozenset(), invoke=OpenFolder())(self.export_versions)

    # --- [SECTIONS]

    @property
    def panel(self) -> Panel:
        """Render History panel: the before frame, its gallery with the chosen render's date and note, the difference tint, the command groups, and the versions of the frame."""
        compared, exported = self.batches
        versions = (*properties(self.browsing, "files"), Layout.row(Button(compared, text="Compare"), Button(exported, text="Export..."), align=True), JobProgress())
        return Panel(
            key="render_history",
            items=(
                Property(DataPath(self.browsing, "baseline"), pages={Baseline.REFERENCE.name: properties(self.browsing, "reference")}),
                Property(DataPath(self.browsing, "shown"), draw=icon_view),
                Label(self.described),
                *properties(self.browsing, "difference"),
                *(Layout(Layout.separator("LINE"), Layout.grid(*map(Button, group), align=True)) for group in self.commands),
                Panel(key="versions", title="Versions", items=(*versions, Layout(self.draw_versions, prerequisites=(VERSIONS, self.opening))), default_closed=True),
            ),
            default_closed=True,
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The render history, the frames, and the pictures made of them."""
        return (HISTORY, VERSIONS, self.frames, self.browsing, self.pictures, self.changes)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the commands, the compare, and the tint of what changed."""

        def refreshed() -> Outcome[None]:
            self.pictures.refresh(addon)
            self.changes.refresh(addon)
            return Ok(None)

        return (
            *chain.from_iterable(self.commands),
            *self.batches,
            self.compare,
            Subscription(self.compare.settings, ("mode",), refreshed),
            Subscription(self.browsing, None, refreshed),
            *((Subscription(bpy.types.Window, ("scene",), HISTORY[addon].follow),) if self.follow_scene else ()),
            Overlay(area=image_editors(self.compare.shown), read=self.difference, draw=draw_masks, draw_type="POST_VIEW", triggers=(self.changes.changed(addon),)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _unless_absent[T](found: Outcome[T], /) -> Outcome[T | None]:
    """Answers nothing where there is no picture to compare with, and passes every other fault on."""
    return Ok(None) if isinstance(found, Error) and all(fault.reason is Reason.ABSENT for fault in found.error) else found


def _open_slot(addon: Addon, context: bpy.types.Context, number: int, /) -> Outcome[bpy.types.Image]:
    """Shows the slot a captured render is in."""

    def chosen(image: bpy.types.Image) -> Outcome[bpy.types.Image]:
        index = next((index for index, slot in enumerate(image.render_slots) if RENDERS[addon].number(slot) == number), None)
        found = present(image, "a render slot holding that render", index)
        return found.bind(lambda held: write(image.render_slots, {"active_index": held})).bind(lambda _: show_image(context, image))

    rendered = context_member(context, bpy.types.Scene).bind(lambda scene: present(scene, "render", scene.render_image))
    return rendered.bind(chosen)


def _files(pattern: str, /) -> Outcome[tuple[tuple[str, PictureFile], ...]]:
    """Reads the pictures in a folder, or on a path with wildcards, each named by its path below the folder they share."""
    if not pattern:
        return Ok(())
    path, readable = Path(bpy.path.abspath(pattern)), frozenset(chain.from_iterable(row.suffixes for row in Format.readable()))
    found = path.iterdir() if path.is_dir() else Path(path.anchor).glob(str(path.relative_to(path.anchor)))
    pictures = tuple(sorted(held for held in found if held.suffix.lower() in readable and held.is_file()))
    shared = os.path.commonpath([held.parent for held in pictures]) if pictures else ""
    return accumulated(PictureFile.of(held).map(lambda file: (str(file.path.relative_to(shared)), file)) for held in pictures)


def _compared[T](
    before: tuple[Frame, ViewedPicture],
    after: tuple[Frame, ViewedPicture],
    measure: Callable[[NDArray[numpy.float32], NDArray[numpy.float32], PyOpenColorIO.Config, str], Outcome[T]],
    /,
    *,
    limit: int | None = None,
) -> Outcome[T]:
    """Measures a picture against another in the colors of the display that shows both, at the size of the smaller one or a longer side of `limit` pixels."""
    (first, earlier), (second, later) = before, after
    config, view = second.config, later.view
    width, height = min(first.size, second.size, key=math.prod)
    if any(abs(up * width / across - height) > 1.0 for across, up in (first.size, second.size)):
        return Error(Fault.of(Reason.OUTSIDE, "Comparison", f"{second.size[0]} by {second.size[1]}", member=f"pictures in the proportions of {first.size[0]} by {first.size[1]}"))
    scale = 1.0 if limit is None else min(1.0, limit / max(width, height))
    size = max(1, round(width * scale)), max(1, round(height * scale))

    def encoded(file: ImageFile, space: str) -> Outcome[NDArray[numpy.float32]]:
        held = config.getColorSpace(file.colorspace)
        if file.colorspace == space or held is None or held.isData():
            return Ok(rgba(file.pixels))
        return converted(config, PyOpenColorIO.ColorSpaceTransform(src=file.colorspace, dst=space), rgba(file.pixels))

    def matched(old: ImageFile, new: ImageFile, display: PyOpenColorIO.ColorSpace) -> Outcome[T]:
        space = display.getName()
        return combined(encoded(old, space), encoded(new, space)).bind(lambda reference, test: measure(reference, test, config, space))

    display = view.display_colorspace(config).or_else_with(lambda: view.colorspace(config).filter(lambda space: not space.isData()))
    named = present(config.getName() or config, f"{view.display}/{view.view}", display)
    return combined(first.sized(size).bind(earlier.formed), second.sized(size).bind(later.formed), named).bind(matched)


def _layered(
    path: Path, version: Version, mark: Color, density: float, reference: NDArray[numpy.float32], picture: NDArray[numpy.float32], config: PyOpenColorIO.Config, space: str, /
) -> Outcome[Path]:
    """Writes a version over its reference, and how visible the difference is over both, as layered TIFF."""
    code, ink = Depth.UINT8.coded, numpy.asarray(mark[:3], dtype=numpy.float32)

    def layer(name: str, plane: NDArray[numpy.float32], /, *, visible: bool) -> PixelLayer:
        straight = unassociated(plane)
        return PixelLayer(name=name, color=code(straight[..., :3]), alpha=code(straight[..., 3]), visible=visible)

    def document(seen: NDArray[numpy.float32]) -> Document:
        straight = unassociated(picture)
        flat = numpy.concatenate((straight[..., :3] + (ink - straight[..., :3]) * seen, numpy.maximum(straight[..., 3:], seen)), axis=-1)
        difference = PixelLayer(name=f"Difference: {version.summary}", color=code(ink), alpha=code(seen[..., 0]))
        return Document(layers=(layer("Reference", reference, visible=False), layer(version.name, picture, visible=True), difference), composite=code(flat), colorspace=space, density=density)

    return perceptual_difference(reference, picture, config, space).map(document).bind(lambda held: held.written(path, config))


def _table(names: tuple[str, ...], versions: tuple[Version, ...], /) -> bytes:
    """Writes one row for each version: its file, grade, measures, the share that changed and the sides of the part that holds most of it."""
    text = io.StringIO(newline="")
    rows = csv.writer(text)
    rows.writerow(("version", "file", "grade", *(metric.name.lower() for metric in Metric), "changed_percent", "left", "bottom", "right", "top"))
    for name, version in zip(names, versions, strict=True):
        box = version.region
        sides = ("",) * 4 if box is None else (box.left, box.bottom, box.right, box.top)
        rows.writerow((version.name, name, version.severity.name.lower(), *(version.measures.get(metric, "") for metric in Metric), version.changed, *sides))
    return text.getvalue().encode()


# --- [COMPOSITION] ----------------------------------------------------------------------

VERSIONS: Final = Resource[list[Outcome[Version]]](made=lambda _addon: nullcontext([]), renewed=lambda _held: [])

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Baseline", "Browsing", "HistoryBrowser", "Version", "ViewedPicture"]
