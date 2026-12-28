"""Soft proof of a picture for the display encoding and bit depth it is delivered in."""

from collections.abc import Callable, Iterable, Mapping
from functools import cached_property, partial
from typing import Annotated, Final, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.layout.items import Label, Layout
from rasm.addons.layout.properties import properties
from rasm.addons.lifecycle.callbacks import Settings, Subscription
from rasm.addons.panels import Panel
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.image_editor import draw_masks, image_editors
from rasm.addons.settings.attachments import Attachment
from rasm.addons.theme import Color, Metrics
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.rasters.color.processors import converted
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth, premultiplied, rgba, unassociated
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Outcome
from rasm.render.previews.feeds import PictureFeed
from rasm.review.frames import Frame, Frames, FrameSource, Place, Plane
from rasm.review.readings import PICTURE

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Destination(bpy.types.PropertyGroup):
    """Encoding the scene's pictures are delivered in, and whether editors proof for it."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Proof", description="Show the picture with the colors and steps the delivered file will hold")]
    gamut: Annotated[bool, bpy.props.BoolProperty(name="Gamut Warning", description="Tint colors the destination changes visibly", default=True)]
    display: Annotated[
        str,
        bpy.props.StringProperty(
            name="Destination", description="Display encoding of the delivered file, the scene's own while empty", search=lambda _owner, _context, _edit: PyOpenColorIO.GetCurrentConfig().getDisplays()
        ),
    ]
    depth: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Color Depth", description="Bits each channel of the delivered file holds", items=enum_items((depth.name, f"{depth.bits}", "") for depth in (Depth.UINT8, Depth.UINT16))
        ),
    ]


DESTINATION: Final = Attachment(key="destination", form=Destination, owner=bpy.types.Scene)


class Proof(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Picture as the screen shows its delivered file, with the pixels the delivery changes and their share in percent."""

    picture: Plane
    changed: Plane
    share: float

    @classmethod
    def of(cls, frame: Frame, view: DisplayView, display: str, depth: Depth, /, *, visible: float = 3.0 / 255.0) -> Outcome[Self]:
        """Encodes the picture a view shows for a display, stores it at a depth, and brings it back to the viewing display. A channel that moves by more than `visible` counts as changed."""
        config = frame.config

        def delivered(formed: ImageFile, space: str) -> Outcome[Self]:
            def stored(plane: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
                match depth:
                    case Depth.UINT8 | Depth.UINT16:
                        levels = numpy.float32(2.0**depth.bits - 1.0)
                        return premultiplied(numpy.rint(numpy.clip(unassociated(plane), 0.0, 1.0) * levels) / levels)
                    case Depth.HALF | Depth.FLOAT:
                        return plane

            def compared(pixels: NDArray[numpy.float32]) -> Self:
                changed = (numpy.abs(pixels[..., :3] - formed.pixels[..., :3]) > visible).any(axis=-1)
                return cls(picture=Plane(rgba(pixels)), changed=Plane(changed), share=100.0 * float(changed.mean()))

            return (
                converted(config, PyOpenColorIO.ColorSpaceTransform(src=formed.colorspace, dst=space), formed.pixels)
                .map(stored)
                .bind(lambda file: converted(config, PyOpenColorIO.ColorSpaceTransform(src=space, dst=formed.colorspace), file))
                .map(compared)
            )

        return combined(frame.shown(view), DisplayView.encoding(config, display)).bind(delivered)


type Delivery = tuple[FrameSource, DisplayView, str, Depth]


class SoftProof(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Draws each scene's proof over the pictures `frames` reads.

    `destination` answers the display and depth a scene delivers in, and `follows` are the settings it reads them from. The scene's own display at 8 bits stands in where it answers nothing.
    Without it, the panel asks for both.
    """

    frames: Frames
    destination: Callable[[Addon, bpy.types.Scene], Outcome[Option[tuple[str, Depth]]]] | None = None
    follows: tuple[Settings, ...] = ()
    warning: Color = (1.0, 0.0, 1.0, 0.75)

    @cached_property
    def proofs(self) -> PictureFeed[Place, Delivery, Proof]:
        """Proofs by the picture on screen, where its scene proofs."""

        def delivered(addon: Addon, editor: bpy.types.Context, source: FrameSource) -> Outcome[Option[Delivery]]:
            def proofed(scene: bpy.types.Scene) -> Outcome[Option[Delivery]]:
                def stated(held: Destination) -> Outcome[Option[Delivery]]:
                    if not held.shown:
                        return Ok(NOTHING)
                    asked = Ok(Some((held.display, Depth[held.depth]))) if self.destination is None else self.destination(addon, scene)

                    def joined(view: DisplayView, found: Option[tuple[str, Depth]]) -> Option[Delivery]:
                        display, depth = found.default_value(("", Depth.UINT8))
                        return Some((source, view, display or scene.display_settings.display_device, depth))

                    return combined(self.frames.view(editor), asked).map(joined)

                return DESTINATION.read(addon, scene).bind(stated)

            return context_member(editor, bpy.types.Scene).bind(proofed)

        def made(addon: Addon, _place: Place, delivery: Delivery) -> Outcome[Proof]:
            source, view, display, depth = delivery
            return self.frames.read(addon, source).bind(lambda frame: Proof.of(frame, view, display, depth))

        return PictureFeed(wanted=lambda addon, context: self.frames.each(addon, context, partial(delivered, addon)), make=made, follows=(self.frames.pictures.changed,))

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The destination, the frames, and the proofs made from them."""
        return (DESTINATION, self.frames, self.proofs)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the drawing of the proof, and its refresh on a changed destination."""

        def redirected() -> Outcome[None]:
            self.proofs.refresh(addon)
            return Ok(None)

        return (
            *(Subscription(settings, None, redirected) for settings in (DESTINATION, *self.follows)),
            Overlay(area=image_editors(PICTURE), read=partial(self.read, addon), draw=draw_proof, triggers=(self.proofs.changed(addon), (DESTINATION, "gamut")), draw_type="POST_VIEW"),
        )

    def ready(self, addon: Addon, context: bpy.types.Context, /) -> Option[Outcome[Proof]]:
        """Returns the proof of the context's editor, or why there is none, once either is known."""
        return self.frames.place(addon, context).bind(partial(self.proofs.shown, addon))

    def read(self, addon: Addon, _metrics: Metrics) -> Outcome[Option[tuple[gpu.types.GPUTexture, tuple[tuple[gpu.types.GPUTexture, Color], ...]]]]:
        """Returns the textures of the shown editor's proof once it is ready."""

        def drawn(held: Destination, proof: Proof) -> Outcome[Option[tuple[gpu.types.GPUTexture, tuple[tuple[gpu.types.GPUTexture, Color], ...]]]]:
            masks: Outcome[tuple[tuple[gpu.types.GPUTexture, Color], ...]] = proof.changed.texture.map(lambda texture: ((texture, self.warning),)) if held.gamut else Ok(())
            return combined(proof.picture.texture, masks).outcome.map(Some)

        match bpy.context.scene, self.ready(addon, bpy.context):
            case bpy.types.Scene() as scene, Some(Ok(proof)):
                return DESTINATION.read(addon, scene).bind(lambda held: drawn(held, proof))
            case _:
                return Ok(NOTHING)

    def state(self, addon: Addon, context: bpy.types.Context) -> Iterable["str | tuple[str, rna_enums.IconItems]"]:
        """States what the destination changes, that the proof is being made, or why it cannot be."""
        pictures, place = self.frames.pictures, self.frames.place(addon, context)
        scene, destination = option.of_optional(context.scene), self.destination
        proofed = scene.bind(lambda found: DESTINATION.read(addon, found).to_option()).filter(lambda held: held.shown).is_some()
        refused = NOTHING if destination is None else scene.bind(lambda found: destination(addon, found).swap().to_option())
        unread = refused.or_else(place.bind(partial(pictures.shown, addon)).bind(lambda made: made.swap().to_option()))
        match place.bind(partial(self.proofs.asked, addon)), self.ready(addon, context), unread:
            case Some((_, _, display, _)), Some(Ok(proof)), _:
                return (f"{proof.share:.1f}% of the picture changes in {display}",)
            case (_, Some(Error(faults)), _) | (_, _, Some(faults)) if proofed:
                return tuple((fault.message, "ERROR") for fault in faults)
            case _ if proofed and place.bind(partial(pictures.asked, addon)).is_some():
                return ("Preparing proof",)
            case _:
                return ()

    @property
    def panel(self) -> Panel:
        """Proof and warning switches, with the share of the picture the delivery changes, under the display and depth where nothing else states them."""
        stated = () if self.destination is not None else (*properties(DESTINATION, "display"), *properties(DESTINATION, "depth", expand=True))
        return Panel(key="soft_proof", title="Proof", default_closed=True, items=(*stated, Layout.row(*properties(DESTINATION, "shown", "gamut", toggle=True), align=True), Label(self.state)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def draw_proof(state: tuple[gpu.types.GPUTexture, tuple[tuple[gpu.types.GPUTexture, Color], ...]], canvas: Canvas) -> None:
    """Draws the proof over the picture, then the warning over the proof."""
    picture, masks = state
    match canvas.space:
        case bpy.types.SpaceImageEditor(zoom=zoom):
            picture.filter_mode(min(zoom) < 1.0)
            canvas.image(picture, Rect(0.0, 0.0, 1.0, 1.0))
            draw_masks(masks, canvas)
        case _:
            return


def destined(addon: Addon, scene: bpy.types.Scene, /) -> Mapping[str, str]:
    """Returns the scene's destination as the settings of a still export."""
    held = addon.log.to_option(DESTINATION.read(addon, scene))
    return held.map(lambda chosen: {"display": chosen.display or scene.display_settings.display_device, "depth": chosen.depth}).default_value({})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Destination", "SoftProof", "destined"]
