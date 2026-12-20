"""Native FFmpeg format settings and HDR encoding requirements."""

from functools import partial
from typing import Final, Self

import bpy
from expression import Error, Ok
import msgspec

from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, Fault, Faults, Outcome
from rasm.render_outputs.errors import OutputReason
from rasm.render_outputs.formats.images import Settings

HDR_VIDEO_CODECS: Final = frozenset({"H265", "AV1"})
HDR_VIDEO_DEPTHS: Final = frozenset({"10", "12"})


class VideoFormat(Settings, frozen=True, kw_only=True):
    """`FFmpegSettings` members including hardware encoding and custom CRF."""

    format: str | msgspec.UnsetType = msgspec.UNSET
    codec: str | msgspec.UnsetType = msgspec.UNSET
    encoder: str | msgspec.UnsetType = msgspec.UNSET
    constant_rate_factor: str | msgspec.UnsetType = msgspec.UNSET
    custom_constant_rate_factor: int | msgspec.UnsetType = msgspec.UNSET
    ffmpeg_preset: str | msgspec.UnsetType = msgspec.UNSET
    ffmpeg_prores_profile: str | msgspec.UnsetType = msgspec.UNSET
    gopsize: int | msgspec.UnsetType = msgspec.UNSET
    use_max_b_frames: bool | msgspec.UnsetType = msgspec.UNSET
    max_b_frames: int | msgspec.UnsetType = msgspec.UNSET
    video_bitrate: int | msgspec.UnsetType = msgspec.UNSET
    minrate: int | msgspec.UnsetType = msgspec.UNSET
    maxrate: int | msgspec.UnsetType = msgspec.UNSET
    muxrate: int | msgspec.UnsetType = msgspec.UNSET
    buffersize: int | msgspec.UnsetType = msgspec.UNSET
    packetsize: int | msgspec.UnsetType = msgspec.UNSET
    use_autosplit: bool | msgspec.UnsetType = msgspec.UNSET
    use_lossless_output: bool | msgspec.UnsetType = msgspec.UNSET
    audio_codec: str | msgspec.UnsetType = msgspec.UNSET
    audio_bitrate: int | msgspec.UnsetType = msgspec.UNSET
    audio_channels: str | msgspec.UnsetType = msgspec.UNSET
    audio_mixrate: int | msgspec.UnsetType = msgspec.UNSET
    audio_volume: float | msgspec.UnsetType = msgspec.UNSET

    @classmethod
    def stored(cls, settings: bpy.types.FFmpegSettings) -> Self:
        """Reads every configured FFmpeg member from `settings`."""
        return msgspec.convert(settings, cls, from_attributes=True)

    def applied(self, settings: bpy.types.FFmpegSettings) -> Outcome[None]:
        """Writes format/codec members before validating hardware encoder availability, rolling back on refusal."""

        def encoded(_: None) -> Outcome[None]:
            match self.encoder:
                case msgspec.UnsetType():
                    return Ok(None)
                case "HARDWARE" if not settings.hardware_encoder_available:
                    return Error(Fault.of(OutputReason.UNSUPPORTED_FORMAT, settings, member="hardware FFmpeg encoder unavailable for selected codec/format"))
                case encoder:
                    return assigned(settings, {("encoder",): encoder})

        def restored(prior: Snapshot, faults: Faults) -> Outcome[None]:
            returned = prior.apply(settings).outcome
            depth = assigned(image_settings, {("color_depth",): prior_depth}) if image_settings is not None and prior_depth else Ok(None)
            return accumulated((Error(faults), returned, depth)).map(lambda _: None)

        scene = settings.id_data
        image_settings = scene.render.image_settings if isinstance(scene, bpy.types.Scene) else None
        prior_depth = image_settings.color_depth if image_settings is not None else None
        paths = {path: value for path, value in self.members().items() if path != ("encoder",)}
        return Snapshot.capture(settings, inactive=True).bind(lambda prior: assigned(settings, paths).bind(encoded).or_else_with(partial(restored, prior)))


def validate_hdr_video(scene: bpy.types.Scene) -> Outcome[None]:
    """Validates HDR video codec (H265/AV1), bit depth (10/12-bit), and hardware encoder availability."""
    render = scene.render
    settings = render.image_settings
    ffmpeg = render.ffmpeg
    view = settings.view_settings if settings.color_management == "OVERRIDE" else scene.view_settings
    match settings.media_type == "VIDEO" or render.is_movie_format, ffmpeg.encoder, view.is_hdr:
        case False, _, _:
            return Ok(None)
        case True, "HARDWARE", _ if not ffmpeg.hardware_encoder_available:
            return Error(Fault.of(OutputReason.UNSUPPORTED_FORMAT, ffmpeg, member="hardware FFmpeg encoder unavailable on this host"))
        case True, _, True if ffmpeg.codec not in HDR_VIDEO_CODECS:
            return Error(Fault.of(OutputReason.UNSUPPORTED_FORMAT, ffmpeg.codec, member=f"HDR video requires codec in {', '.join(sorted(HDR_VIDEO_CODECS))}"))
        case True, _, True if settings.color_depth not in HDR_VIDEO_DEPTHS:
            return Error(Fault.of(OutputReason.UNSUPPORTED_FORMAT, settings.color_depth, member=f"HDR video requires color depth in {', '.join(sorted(HDR_VIDEO_DEPTHS))}"))
        case _:
            return Ok(None)


__all__ = ["HDR_VIDEO_CODECS", "HDR_VIDEO_DEPTHS", "VideoFormat", "validate_hdr_video"]
