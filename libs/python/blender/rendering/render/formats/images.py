"""Image and video encoding, file output slots and HDR requirements."""

from collections.abc import Generator, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from itertools import chain
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.operators.results import Finished
from rasm.addons.settings.presets import Preset
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, values_of
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.interface.presets import PresetList
from rasm.image_data.color.management import EmulationMode
from rasm.nodes.trees.traversal import nested
from rasm.rasters.files.buffers import Depth
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit, unwrap
from rasm.render_jobs.outputs import Output

# --- [VALUES] ---------------------------------------------------------------------------

_LINEAR_SPACE: Final = bpy.types.ImageFormatSettings.bl_rna.properties["linear_colorspace_settings"]
EXR: Final = frozenset({"OPEN_EXR", "OPEN_EXR_MULTILAYER"})
EXTENSIONS: Final = MappingProxyType({
    item.identifier: suffix
    for item in Descriptor.of(bpy.types.ImageFormatSettings, ("file_format",), bpy.types.EnumProperty).prop.enum_items
    for _, _, suffix in (item.name.removesuffix(")").partition("("),)
    if suffix
})

# --- [TYPES] ----------------------------------------------------------------------------


class Settings(msgspec.Struct, frozen=True, kw_only=True):
    """Native format members and the settings structs they contain."""

    def members(self, owner: RnaPath = ()) -> Mapping[RnaPath, Value]:
        """Flattens supplied native values to member paths under the owner."""
        return dict(chain.from_iterable(_format_values((*owner, name), value) for name, value in msgspec.structs.asdict(self).items()))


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
    interop_id: str | msgspec.UnsetType = msgspec.UNSET


class Stereo3dFormat(Settings, frozen=True, kw_only=True):
    """`Stereo3dFormat` members."""

    display_mode: str | msgspec.UnsetType = msgspec.UNSET
    anaglyph_type: str | msgspec.UnsetType = msgspec.UNSET
    interlace_type: str | msgspec.UnsetType = msgspec.UNSET
    use_interlace_swap: bool | msgspec.UnsetType = msgspec.UNSET
    use_sidebyside_crosseyed: bool | msgspec.UnsetType = msgspec.UNSET
    use_squeezed_frame: bool | msgspec.UnsetType = msgspec.UNSET


class OutputFormat(Settings, frozen=True, kw_only=True):
    """`ImageFormatSettings` members, including `media_type`, `use_exr_interleave`, and `color_management`."""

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
        values = {name: getattr(settings, name) for name in cls.__struct_fields__ if name != _LINEAR_SPACE.identifier or _colorspace_initialized(settings)}
        return msgspec.convert(values, cls, from_attributes=True)

    @property
    def layered(self) -> bool:
        """Whether the format writes one multilayer file."""
        return self.media_type == "MULTI_LAYER_IMAGE" or self.file_format == "OPEN_EXR_MULTILAYER"

    def applied(self, settings: bpy.types.ImageFormatSettings) -> Outcome[None]:
        """Writes the set members onto image format settings."""
        with ExitStack() as rollback:
            return commit(self._staged(settings, rollback), rollback)

    def _staged(self, settings: bpy.types.ImageFormatSettings, rollback: ExitStack) -> Outcome[None]:
        scene = settings.id_data
        members = self.members()
        selectors = ("media_type", "file_format")

        def stage(image: Snapshot) -> Outcome[None]:
            if isinstance(scene, bpy.types.Scene) and settings == scene.render.image_settings and any((name,) in members for name in selectors):
                ffmpeg = scene.render.ffmpeg
                prior = values_of(settings, selectors)

                def stage_video(video: Snapshot) -> Outcome[None]:
                    rollback.callback(lambda: unwrap(image.apply(settings).outcome))
                    rollback.callback(lambda: unwrap(video.apply(ffmpeg).outcome))
                    rollback.callback(lambda: unwrap(assigned(settings, prior)))
                    return assigned(settings, members)

                return Snapshot.capture(ffmpeg, inactive=True).bind(stage_video)

            rollback.callback(lambda: unwrap(image.apply(settings).outcome))
            return assigned(settings, members)

        return _image_snapshot(settings).bind(stage)

    @contextmanager
    def held(self, settings: bpy.types.ImageFormatSettings) -> Generator[Outcome[None]]:
        """Writes the format for the scope, the whole prior struct, pointer members included, restored on exit on every path."""
        with ExitStack() as rollback:
            outcome = self._staged(settings, rollback)
            if outcome.is_error():
                rollback.close()
            yield outcome


# --- [OPERATIONS] -----------------------------------------------------------------------


def _colorspace_initialized(settings: bpy.types.ImageFormatSettings) -> bool:
    return settings.has_linear_colorspace or settings.color_management == "OVERRIDE" or not isinstance(settings.id_data, bpy.types.Scene) or settings.linear_colorspace_settings.interop_id != "NONE"


def _image_snapshot(settings: bpy.types.ImageFormatSettings) -> Outcome[Snapshot]:
    selection = NOTHING if _colorspace_initialized(settings) else Some(Descriptor.saved(settings, lambda prop: prop != _LINEAR_SPACE, inactive=True))
    return Snapshot.capture(settings, selection, inactive=True)


def _format_values(path: RnaPath, value: object) -> Iterator[tuple[RnaPath, Value]]:
    match value:
        case Settings():
            yield from value.members(path).items()
        case bool() | int() | float() | str():
            yield path, value
        case _:
            return


def storage_depth(settings: bpy.types.ImageFormatSettings) -> Option[Depth]:
    """Return the matching native raster storage depth."""
    bits = int(settings.color_depth)
    depths = (Depth.HALF, Depth.FLOAT) if settings.file_format in EXR or settings.file_format == "HDR" else (Depth.UINT8, Depth.UINT16)
    return option.of_optional(next((depth for depth in depths if depth.bits == bits), None))


def code_step(settings: bpy.types.ImageFormatSettings) -> float:
    """Return the step between adjacent integer codes, or zero for float storage."""
    return 0.0 if settings.file_format in EXR or settings.file_format == "HDR" else 1.0 / ((1 << int(settings.color_depth)) - 1)


def rounds_straight(settings: bpy.types.ImageFormatSettings) -> bool:
    """Whether the writer rounds straight color, as every integer format holding alpha does but 16-bit TIFF, which stores associated alpha."""
    return code_step(settings) > 0 and settings.color_mode in {"RGBA", "BW_A"} and (settings.file_format, settings.color_depth) != ("TIFF", "16")


def extension(settings: bpy.types.ImageFormatSettings) -> Option[str]:
    """Returns the still suffix the host's name of a format states, `.j2c` for a JPEG2000 codestream, Nothing for a movie format."""
    return option.of_optional(".j2c" if (settings.file_format, settings.jpeg2k_codec) == ("JPEG2000", "J2K") else EXTENSIONS.get(settings.file_format))


def file_format_owner(node: bpy.types.CompositorNodeOutputFile, item: bpy.types.NodeCompositorFileOutputItem | None, /) -> bpy.types.CompositorNodeOutputFile | bpy.types.NodeCompositorFileOutputItem:
    """Select the writer's effective format and render-colorspace settings."""
    return item if item is not None and item.override_node_format and node.format.file_format != "OPEN_EXR_MULTILAYER" else node


def image_formats(scene: bpy.types.Scene) -> tuple[bpy.types.ImageFormatSettings, ...]:
    """Returns scene, nested File Output, and overriding item formats once per tree."""
    formats = (
        owner.format
        for tree in nested(effect.node_group for effect in scene.compositor_effects if isinstance(effect.node_group, bpy.types.CompositorNodeTree))
        for node in tree.nodes
        if isinstance(node, bpy.types.CompositorNodeOutputFile)
        for owner in (node, *(file_format_owner(node, item) for item in node.file_output_items))
    )
    return tuple(dict.fromkeys(chain((scene.render.image_settings,), formats)))


def captured_format(context: bpy.types.Context) -> Outcome[Snapshot]:
    """Context scene's output format settings."""
    return context_member(context, bpy.types.Scene).bind(lambda scene: Snapshot.capture(scene.render.image_settings))


# --- [COMPOSITION] ----------------------------------------------------------------------

format_listing: Final = PresetList(
    preset=Preset(key="image_formats", decoder=msgspec.json.Decoder(Snapshot)),
    current=lambda _addon, context: captured_format(context),
    apply=lambda _addon, context, value: context_member(context, bpy.types.Scene).bind(lambda scene: Finished.of(value.apply(scene.render.image_settings), unchanged="Output format holds preset")),
    matches=lambda _addon, context, values: captured_format(context).map(lambda held: tuple(not held.tree.updates_from(value.tree) for value in values)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "EXR",
    "Colorspace",
    "DisplaySettings",
    "OutputFormat",
    "Settings",
    "Stereo3dFormat",
    "ViewSettings",
    "captured_format",
    "code_step",
    "extension",
    "format_listing",
    "image_formats",
    "rounds_straight",
    "storage_depth",
]
