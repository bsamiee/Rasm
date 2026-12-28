"""Soft proof of a picture for the display encoding and bit depth it is delivered in."""

from collections.abc import Iterable, Mapping
from contextlib import nullcontext
from functools import cached_property, partial
from itertools import chain, starmap
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import Value
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.overlays import Overlay
from rasm.editors.drawing.textures import uploaded
from rasm.editors.image_editor.viewers import draw_masks, image_editors, mask_texture
from rasm.editors.layout.containers import aligned
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Keywords, Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.text import Label
from rasm.editors.rectangles import Rect
from rasm.editors.theme import Color, Metrics
from rasm.rasters.color.processors import converted
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth, premultiplied, rgba, unassociated
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Outcome
from rasm.render_sessions.previews.cache import PreviewCache
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue

from .frames import Frame, FRAMES, picture_key, READ, shown_editors
from .scopes import PICTURE

# --- [VALUES] ---------------------------------------------------------------------------

VISIBLE_CHANGE: Final = 3.0 / 255.0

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


class Proof(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Picture as the screen shows its delivered file, with the pixels the delivery changes."""

    pixels: NDArray[numpy.float32]
    changed: NDArray[numpy.bool]

    @classmethod
    def of(cls, frame: Frame, display: str, depth: Depth) -> Outcome["Proof"]:
        """Encodes the viewed picture for a display, stores it at a depth, and brings it back to the viewing display."""
        config, levels = frame.config, 2.0**depth.bits - 1.0

        def delivered(formed: ImageFile, space: str) -> Outcome[Proof]:
            def stored(plane: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
                return premultiplied(numpy.rint(numpy.clip(unassociated(plane), 0.0, 1.0) * numpy.float32(levels)) / numpy.float32(levels))

            def compared(pixels: NDArray[numpy.float32]) -> Proof:
                return cls(pixels=pixels, changed=(numpy.abs(pixels[..., :3] - formed.pixels[..., :3]) > VISIBLE_CHANGE).any(axis=-1))

            return (
                converted(config, PyOpenColorIO.ColorSpaceTransform(src=formed.colorspace, dst=space), formed.pixels)
                .map(stored)
                .bind(lambda file: converted(config, PyOpenColorIO.ColorSpaceTransform(src=space, dst=formed.colorspace), file))
                .map(compared)
            )

        return combined(frame.view.image(config, rgba(frame.linear), frame.working), DisplayView.encoding(config, display)).bind(delivered)

    @property
    def share(self) -> float:
        """Share of the picture the delivery changes, in percent."""
        return 100.0 * float(self.changed.mean())

    @cached_property
    def picture(self) -> Outcome[gpu.types.GPUTexture]:
        """Uploads the proofed picture at its first draw."""
        return uploaded(self.pixels)

    @cached_property
    def mask(self) -> Outcome[gpu.types.GPUTexture]:
        """Uploads the changed pixels at the first draw of the warning."""
        return mask_texture(self.changed.astype(numpy.float32))


PROOFS: Final = Resource[PreviewCache[tuple[int, int], tuple[Frame, str, str], Outcome[Proof]]](made=lambda _identity: nullcontext(PreviewCache()), renewed=Some(lambda _held: PreviewCache()))


class SoftProof(msgspec.Struct, frozen=True, kw_only=True):
    """Draws each scene's proof over the pictures `frames` reads."""

    frames: Declaration
    warning: Color = (1.0, 0.0, 1.0, 0.75)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the destination, the proofs and the frames they are made from."""
        return (DESTINATION, PROOFS, self.frames, PreviewQueue())

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns the proof feed, its refresh on a changed destination, and its drawing."""

        def redirected() -> Outcome[None]:
            PreviewQueue.invalidate(identity, feed=queued)
            return READ[identity].fired()

        return DESTINATION.bound(identity).map(
            lambda attached: (
                PreviewFeed(feed=queued),
                *Subscription.group(attached.form, redirected),
                Overlay(area=image_editors(PICTURE), read=partial(self.read, identity), draw=draw_proof, triggers=(READ[identity],), draw_type="POST_VIEW"),
            )
        )

    def read(self, identity: Identity, _metrics: Metrics) -> Outcome[Option[tuple[gpu.types.GPUTexture, tuple[tuple[gpu.types.GPUTexture, Color], ...]]]]:
        """Returns the textures of the shown editor's proof once it is ready."""

        def drawn(held: Destination, proof: Proof) -> Outcome[Option[tuple[gpu.types.GPUTexture, tuple[tuple[gpu.types.GPUTexture, Color], ...]]]]:
            masks: Outcome[tuple[tuple[gpu.types.GPUTexture, Color], ...]] = proof.mask.map(lambda texture: ((texture, self.warning),)) if held.gamut else Ok(())
            return combined(proof.picture, masks).outcome.map(Some)

        match bpy.context.scene, ready(identity, bpy.context):
            case bpy.types.Scene() as scene, Some(Ok(proof)):
                return DESTINATION.read(identity, scene).bind(lambda held: drawn(held, proof))
            case _:
                return Ok(NOTHING)

    @property
    def section(self) -> Section:
        """Destination, proof and warning switches, with the share of the picture the delivery changes."""
        return Section(
            key="soft_proof",
            title=Some("Proof"),
            rows=(
                Property(target=Member(root=DESTINATION, path=("display",))),
                Property(target=Member(root=DESTINATION, path=("depth",)), keywords={"expand": True}),
                Layout(rows=tuple(Property(target=Member(root=DESTINATION, path=(name,)), keywords={"toggle": True}) for name in ("shown", "gamut")), container=Some(aligned)),
                Layout(builder=Some(lambda identity: Ok((Label(text=partial(proof_state, identity)),)))),
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def asked(identity: Identity, scene: bpy.types.Scene, space: bpy.types.Space | None, /) -> Option[tuple[tuple[int, int], tuple[Frame, str, str]]]:
    """Returns the picture an editor shows with the destination its scene proofs for, absent while the proof is off."""

    def requested(held: Destination) -> Option[tuple[tuple[int, int], tuple[Frame, str, str]]]:
        display = held.display or scene.display_settings.display_device
        return picture_key(scene, space).bind(lambda key: option.of_optional(FRAMES[identity].get(key)).map(lambda frame: (key, (frame, display, held.depth))))

    return identity.telemetry.settled(DESTINATION.read(identity, scene)).filter(lambda held: held.shown).bind(requested)


def ready(identity: Identity, context: bpy.types.Context, /) -> Option[Outcome[Proof]]:
    """Returns the finished proof of the context's editor."""
    return option.of_optional(context.scene).bind(lambda scene: asked(identity, scene, context.space_data)).bind(lambda wanted: PROOFS[identity].value(*wanted))


def queued(identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
    """Queues the missing proof of each editor on screen and drops the ones no editor shows."""
    cache = PROOFS[identity]
    wanted = dict(pair for scene, space in shown_editors() for pair in asked(identity, scene, space).to_list())
    seq.iter(cache.held.__delitem__)(cache.held.keys() - wanted.keys())

    def made(key: tuple[int, int], request: tuple[Frame, str, str], token: object) -> Outcome[None]:
        frame, display, depth = request
        cache.published(key, token, Proof.of(frame, display, Depth[depth]))
        return READ[identity].fired()

    def missing(key: tuple[int, int], request: tuple[Frame, str, str]) -> tuple[PreviewJob, ...]:
        _, token, found = cache.wanting(key, request)
        return () if found.is_some() else (PreviewJob(place=key, key=token, rank=PreviewPriority.SHOWN, run=partial(made, key, request, token)),)

    return Ok(tuple(chain.from_iterable(starmap(missing, wanted.items()))))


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


def proof_state(identity: Identity, context: bpy.types.Context) -> Iterable[str | Keywords]:
    """States what the destination changes, that the proof is being made, or why it cannot be."""
    match option.of_optional(context.scene).bind(lambda scene: asked(identity, scene, context.space_data)), ready(identity, context):
        case Some((_, (_, display, _))), Some(Ok(proof)):
            return (f"{proof.share:.1f}% of the picture changes in {display}",)
        case Some(), Some(Error(faults)):
            return tuple({"text": fault.message, "icon": "ERROR"} for fault in faults)
        case Some(), _:
            return ("Preparing proof",)
        case _:
            return ()


def destined(identity: Identity, scene: bpy.types.Scene, /) -> Mapping[str, Value]:
    """Returns the scene's destination as the settings of a still export."""
    held = identity.telemetry.settled(DESTINATION.read(identity, scene))
    return held.map(lambda chosen: {"display": chosen.display or scene.display_settings.display_device, "depth": chosen.depth}).default_value({})
