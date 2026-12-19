"""Image and Blender 5.4 FFmpeg video format settings, HDR video validation, File Output node items, and written file storage."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, Ok, Option, option
import msgspec

from rasm.imaging.files.buffers import Depth
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.trees import transfer
from rasm.rendering.errors import RenderReason
from rasm.rendering.outputs import Output

from ...commands.operators import answered
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.paths import RnaPath, rooted
from ...data.rna.snapshots import assigned, Snapshot, SNAPSHOT_DECODER
from ...nodes.graph import member_paths
from ...nodes.trees import nested
from ...settings.presets import Preset
from ...ui.layout.presets import Listing
from ..color.spaces import EmulationMode

# --- [CONSTANTS] ------------------------------------------------------------------------

EXR: Final = frozenset({"OPEN_EXR", "OPEN_EXR_MULTILAYER"})
HDR_VIDEO_CODECS: Final = frozenset({"H265", "AV1"})
HDR_VIDEO_DEPTHS: Final = frozenset({"10", "12"})
EXTENSIONS: Final = MappingProxyType({
    item.identifier: suffix
    for item in Descriptor.of(bpy.types.ImageFormatSettings, ("file_format",), bpy.types.EnumProperty).prop.enum_items
    for _, _, suffix in (item.name.removesuffix(")").partition("("),)
    if suffix
})

# --- [MODELS] ---------------------------------------------------------------------------


class Settings(msgspec.Struct, frozen=True, kw_only=True):
    """Native format members and the settings structs they contain."""

    def members(self, owner: RnaPath = ()) -> Mapping[RnaPath, Value]:
        """Flattens supplied native values to member paths under the owner."""
        return {
            path: value
            for name, held in msgspec.structs.asdict(self).items()
            for path, value in (held.members((*owner, name)).items() if isinstance(held, Settings) else (((*owner, name), held),) if isinstance(held, bool | int | float | str) else ())
        }


class DisplaySettings(Settings, frozen=True, kw_only=True):
    """Display device and emulation carried by image format settings."""

    display_device: str | msgspec.UnsetType = msgspec.UNSET
    emulation: EmulationMode | msgspec.UnsetType = msgspec.UNSET


class ViewSettings(Settings, frozen=True, kw_only=True):
    """View formation carried by image format settings."""

    view_transform: str | msgspec.UnsetType = msgspec.UNSET
    look: str | msgspec.UnsetType = msgspec.UNSET
    exposure: float | msgspec.UnsetType = msgspec.UNSET
    gamma: float | msgspec.UnsetType = msgspec.UNSET
    use_curve_mapping: bool | msgspec.UnsetType = msgspec.UNSET
    use_white_balance: bool | msgspec.UnsetType = msgspec.UNSET
    white_balance_temperature: float | msgspec.UnsetType = msgspec.UNSET
    white_balance_tint: float | msgspec.UnsetType = msgspec.UNSET


class Colorspace(Settings, frozen=True, kw_only=True):
    """`ColorManagedInputColorspaceSettings` members."""

    name: str | msgspec.UnsetType = msgspec.UNSET


class Stereo3dFormat(Settings, frozen=True, kw_only=True):
    """`Stereo3dFormat` members."""

    display_mode: str | msgspec.UnsetType = msgspec.UNSET
    anaglyph_type: str | msgspec.UnsetType = msgspec.UNSET
    interlace_type: str | msgspec.UnsetType = msgspec.UNSET
    use_interlace_swap: bool | msgspec.UnsetType = msgspec.UNSET
    use_sidebyside_crosseyed: bool | msgspec.UnsetType = msgspec.UNSET
    use_squeezed_frame: bool | msgspec.UnsetType = msgspec.UNSET


class OutputFormat(Settings, frozen=True, kw_only=True):
    """`ImageFormatSettings` members, including Blender 5.4 `media_type`, `use_exr_interleave`, and `color_management`."""

    media_type: str | msgspec.UnsetType = msgspec.UNSET
    file_format: str | msgspec.UnsetType = msgspec.UNSET
    color_mode: str | msgspec.UnsetType = msgspec.UNSET
    color_depth: str | msgspec.UnsetType = msgspec.UNSET
    quality: int | msgspec.UnsetType = msgspec.UNSET
    compression: int | msgspec.UnsetType = msgspec.UNSET
    use_preview: bool | msgspec.UnsetType = msgspec.UNSET
    exr_codec: str | msgspec.UnsetType = msgspec.UNSET
    use_exr_interleave: bool | msgspec.UnsetType = msgspec.UNSET
    use_jpeg2k_ycc: bool | msgspec.UnsetType = msgspec.UNSET
    use_jpeg2k_cinema_preset: bool | msgspec.UnsetType = msgspec.UNSET
    use_jpeg2k_cinema_48: bool | msgspec.UnsetType = msgspec.UNSET
    jpeg2k_codec: str | msgspec.UnsetType = msgspec.UNSET
    tiff_codec: str | msgspec.UnsetType = msgspec.UNSET
    use_cineon_log: bool | msgspec.UnsetType = msgspec.UNSET
    cineon_black: int | msgspec.UnsetType = msgspec.UNSET
    cineon_white: int | msgspec.UnsetType = msgspec.UNSET
    cineon_gamma: float | msgspec.UnsetType = msgspec.UNSET
    views_format: str | msgspec.UnsetType = msgspec.UNSET
    stereo_3d_format: Stereo3dFormat | msgspec.UnsetType = msgspec.UNSET
    color_management: str | msgspec.UnsetType = msgspec.UNSET
    view_settings: ViewSettings | msgspec.UnsetType = msgspec.UNSET
    display_settings: DisplaySettings | msgspec.UnsetType = msgspec.UNSET
    linear_colorspace_settings: Colorspace | msgspec.UnsetType = msgspec.UNSET

    @classmethod
    def exr(cls, output: Output, *, layered: bool) -> Outcome[Self]:
        """Returns the EXR an output class writes (multi-part when layered), half-float DWAB for beauty and full-float ZIP for data and mattes, refusing preview."""
        match output:
            case Output.PREVIEW:
                return Error(Fault.of(Reason.OUTSIDE, "File Output class", output.name, member=", ".join(member.name for member in Output if member is not Output.PREVIEW)))
            case _:
                beauty = output is Output.BEAUTY
                return Ok(
                    cls(
                        media_type="MULTI_LAYER_IMAGE" if layered else "IMAGE",
                        file_format="OPEN_EXR_MULTILAYER" if layered else "OPEN_EXR",
                        use_exr_interleave=False if layered else msgspec.UNSET,
                        color_depth="16" if beauty else "32",
                        exr_codec="DWAB" if beauty else "ZIP",
                    )
                )

    @classmethod
    def stored(cls, settings: bpy.types.ImageFormatSettings) -> Self:
        """Reads every member image format settings hold."""
        return msgspec.convert(settings, cls, from_attributes=True)

    @property
    def layered(self) -> bool:
        """Whether the format writes one multilayer file."""
        return self.media_type == "MULTI_LAYER_IMAGE" or self.file_format == "OPEN_EXR_MULTILAYER"

    def applied(self, settings: bpy.types.ImageFormatSettings) -> Outcome[None]:
        """Writes the set members onto image format settings."""
        return assigned(settings, member_paths(self.members()))

    @contextmanager
    def held(self, settings: bpy.types.ImageFormatSettings) -> Generator[Outcome[None]]:
        """Writes the format for the scope, the whole prior struct, pointer members included, restored on exit on every path."""
        with ExitStack() as restore:
            yield Snapshot.capture(settings, inactive=True).map(lambda prior: restore.callback(prior.apply, settings)).bind(lambda _: self.applied(settings))


class VideoFormat(Settings, frozen=True, kw_only=True):
    """Blender 5.4 `FFmpegSettings` members including hardware encoding and custom CRF."""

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
    audio_codec: str | msgspec.UnsetType = msgspec.UNSET

    @classmethod
    def stored(cls, settings: bpy.types.FFmpegSettings) -> Self:
        """Reads every configured FFmpeg member from `settings`."""
        return msgspec.convert(settings, cls, from_attributes=True)

    def applied(self, settings: bpy.types.FFmpegSettings) -> Outcome[None]:
        """Writes format/codec members before validating hardware encoder availability, rolling back on refusal."""
        paths = member_paths(self.members())
        encoder_key = ("encoder",)
        non_encoder = {path: value for path, value in paths.items() if path != encoder_key}

        def apply_with_rollback(prior: Snapshot) -> Outcome[None]:
            def rollback_error(faults: Faults) -> Outcome[None]:
                prior.apply(settings)
                return Error(faults)

            def encoded(_done: None) -> Outcome[None]:
                match self.encoder, paths.get(encoder_key, msgspec.UNSET):
                    case "HARDWARE", _ if not settings.hardware_encoder_available:
                        return Error(Fault.of(RenderReason.UNSUPPORTED_FORMAT, settings, member="hardware FFmpeg encoder unavailable for selected codec/format"))
                    case _, msgspec.UnsetType():
                        return Ok(None)
                    case _, value:
                        return assigned(settings, {encoder_key: value})

            return assigned(settings, non_encoder).bind(encoded).or_else_with(rollback_error)

        return Snapshot.capture(settings, inactive=True).bind(apply_with_rollback)


# --- [OPERATIONS] -----------------------------------------------------------------------


def validate_hdr_video(scene: bpy.types.Scene) -> Outcome[None]:
    """Validates Blender 5.4 HDR video codec (H265/AV1), bit depth (10/12-bit), and hardware encoder availability."""
    render = scene.render
    settings = render.image_settings
    ffmpeg = render.ffmpeg
    view = settings.view_settings if settings.color_management == "OVERRIDE" else scene.view_settings
    match settings.media_type == "VIDEO" or render.is_movie_format, ffmpeg.encoder, view.is_hdr:
        case False, _, _:
            return Ok(None)
        case True, "HARDWARE", _ if not ffmpeg.hardware_encoder_available:
            return Error(Fault.of(RenderReason.UNSUPPORTED_FORMAT, ffmpeg, member="hardware FFmpeg encoder unavailable on this host"))
        case True, _, True if ffmpeg.codec not in HDR_VIDEO_CODECS:
            return Error(Fault.of(RenderReason.UNSUPPORTED_FORMAT, ffmpeg.codec, member=f"HDR video requires codec in {', '.join(sorted(HDR_VIDEO_CODECS))}"))
        case True, _, True if settings.color_depth not in HDR_VIDEO_DEPTHS:
            return Error(Fault.of(RenderReason.UNSUPPORTED_FORMAT, settings.color_depth, member=f"HDR video requires color depth in {', '.join(sorted(HDR_VIDEO_DEPTHS))}"))
        case _:
            return Ok(None)


def storage_depth(settings: bpy.types.ImageFormatSettings) -> Option[Depth]:
    """Returns the depth storing the format's bits, the float type of a linear format and else the integer one, Nothing for packed 10-bit and 12-bit files."""
    bits = int(settings.color_depth)
    return option.of_optional(min((depth for depth in Depth if depth.bits == bits), key=lambda depth: -depth if settings.has_linear_colorspace else depth, default=None))


def code_step(settings: bpy.types.ImageFormatSettings) -> float:
    """Returns the value between adjacent integer codes the format stores, 0 for a linear format, which stores floats."""
    return 0.0 if settings.has_linear_colorspace else 1.0 / ((1 << int(settings.color_depth)) - 1)


def rounds_straight(settings: bpy.types.ImageFormatSettings) -> bool:
    """Whether the writer rounds straight color, as every integer format holding alpha does but 16-bit TIFF, which stores associated alpha."""
    return not settings.has_linear_colorspace and settings.color_mode == "RGBA" and not (settings.file_format == "TIFF" and settings.color_depth == "16")


def extension(settings: bpy.types.ImageFormatSettings) -> Option[str]:
    """Returns the still suffix the host's name of a format states, `.j2c` for a JPEG2000 codestream, Nothing for a movie format."""
    return option.of_optional(".j2c" if (settings.file_format, settings.jpeg2k_codec) == ("JPEG2000", "J2K") else EXTENSIONS.get(settings.file_format))


def image_formats(scene: bpy.types.Scene) -> tuple[bpy.types.ImageFormatSettings, ...]:
    """Returns scene, nested File Output, and overriding item formats once per tree."""
    nodes = tuple(
        node
        for tree in nested(effect.node_group for effect in scene.compositor_effects if isinstance(effect.node_group, bpy.types.CompositorNodeTree))
        for node in tree.nodes
        if isinstance(node, bpy.types.CompositorNodeOutputFile)
    )
    return (scene.render.image_settings, *(node.format for node in nodes), *(item.format for node in nodes for item in node.file_output_items if item.override_node_format))


def captured_format(context: bpy.types.Context) -> Outcome[Snapshot]:
    """Context scene's output format settings."""
    return rooted(bpy.types.Scene, context).bind(lambda scene: Snapshot.capture(scene.render.image_settings))


# --- [COMPOSITION] ----------------------------------------------------------------------

format_listing: Final = Listing(
    preset=Preset(key="image_formats", decoder=SNAPSHOT_DECODER),
    current=captured_format,
    matches=lambda context, values: captured_format(context).map(lambda held: tuple(not transfer(held.tree, value.tree) for value in values)),
    applied=lambda context, value: rooted(bpy.types.Scene, context).bind(lambda scene: answered(value.apply(scene.render.image_settings), "Output format holds preset")),
)
