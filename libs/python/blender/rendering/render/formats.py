"""How a picture is written: Blender's image format settings as one value, what follows from them, and presets of them."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
import os
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.presets import PresetList
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.settings.presets import Preset
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import beneath, joined
from rasm.datablocks.rna.structs import context_member, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.rasters.files.buffers import Depth
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.render_jobs.outputs import Output

# --- [VALUES] ---------------------------------------------------------------------------

EXR: Final = frozenset({"OPEN_EXR", "OPEN_EXR_MULTILAYER"})
EXTENSIONS: Final = MappingProxyType({
    item.identifier: suffix
    for item in Descriptor.of(bpy.types.ImageFormatSettings, "file_format", bpy.types.EnumProperty).prop.enum_items
    for _, _, suffix in (item.name.removesuffix(")").partition("("),)
    if suffix
})
SETTINGS: Final = tuple(leaf for setting in Descriptor.saved(bpy.types.ImageFormatSettings) for leaf in setting.leaves() if leaf.valued())
LINEAR_SPACE: Final = bpy.types.ImageFormatSettings.bl_rna.properties["linear_colorspace_settings"].identifier

IMAGE, MOVIE = (Descriptor.of(bpy.types.Scene, path, bpy.types.PointerProperty) for path in ("render.image_settings", "render.ffmpeg"))

# --- [TYPES] ----------------------------------------------------------------------------


class OutputFormat(msgspec.Struct, frozen=True):
    """Image format settings by data path, such as `OutputFormat({"file_format": "TIFF", "color_depth": "16"})`.

    A setting left out stays as it is where the format is written. What the others imply, such as `depth`, reads the stated ones alone.
    """

    values: Mapping[str, Value] = MappingProxyType({})

    @classmethod
    def exr(cls, output: Output, *, layered: bool) -> Outcome[Self]:
        """Returns the EXR an output class writes (multi-part when layered), half-float DWAB for beauty and full-float ZIP for data and mattes, refusing preview."""
        match output:
            case Output.PREVIEW:
                return Error(Fault.of(Reason.OUTSIDE, "File Output class", output.name, member=", ".join(member.name for member in Output if member is not Output.PREVIEW)))
            case _:
                beauty = output is Output.BEAUTY
                return Ok(
                    cls({
                        "media_type": "MULTI_LAYER_IMAGE" if layered else "IMAGE",
                        "file_format": "OPEN_EXR_MULTILAYER" if layered else "OPEN_EXR",
                        **({"use_exr_interleave": False} if layered else {}),
                        "color_depth": "16" if beauty else "32",
                        "exr_codec": "DWAB" if beauty else "ZIP",
                    })
                )

    @classmethod
    def lossless(cls, space: str | None = None, /, *, layered: bool = False) -> Self:
        """Returns the EXR that keeps every pixel as it is, with alpha and every view, in the working space of the scene or a linear space."""
        return cls({
            "media_type": "MULTI_LAYER_IMAGE" if layered else "IMAGE",
            "file_format": "OPEN_EXR_MULTILAYER" if layered else "OPEN_EXR",
            "color_mode": "RGBA",
            "color_depth": "32",
            "exr_codec": "ZIP",
            "use_exr_interleave": False,
            "use_preview": False,
            "views_format": "MULTIVIEW",
            "color_management": "FOLLOW_SCENE" if space is None else "OVERRIDE",
            **({} if space is None else {"linear_colorspace_settings.name": space}),
        })

    @classmethod
    def stored(cls, settings: bpy.types.ImageFormatSettings, /) -> Self:
        """Reads every setting. A scene's linear color space is left out until Blender has set it up."""
        ready = (
            settings.has_linear_colorspace or settings.color_management == "OVERRIDE" or not isinstance(settings.id_data, bpy.types.Scene) or settings.linear_colorspace_settings.interop_id != "NONE"
        )
        return cls({
            leaf.path: leaf.read(holder)
            for leaf in SETTINGS
            if ready or not beneath(leaf.path, LINEAR_SPACE)
            for holder in struct_at(settings, leaf.owner).to_list()
            if leaf.restorable(holder).is_some()
        })

    # --- [FACTS]

    @property
    def file_format(self) -> Value | None:
        """Identifier of the file format, `None` where it is left out."""
        return self.values.get("file_format")

    @property
    def layered(self) -> bool:
        """Whether the format writes one multilayer file."""
        return self.values.get("media_type") == "MULTI_LAYER_IMAGE" or self.file_format == "OPEN_EXR_MULTILAYER"

    @property
    def _bits(self) -> int:
        return int(str(self.values.get("color_depth", 0)))

    @property
    def _is_float(self) -> bool:
        return self.file_format in EXR or self.file_format == "HDR"

    @property
    def depth(self) -> Depth | None:
        """Storage of a channel, `None` for one that no raster has, such as the 10 bits of a movie."""
        return next((depth for depth in ((Depth.HALF, Depth.FLOAT) if self._is_float else (Depth.UINT8, Depth.UINT16)) if depth.bits == self._bits), None)

    @property
    def code_step(self) -> float:
        """Distance between two neighboring codes of a channel, zero for float storage."""
        return 0.0 if self._is_float or not self._bits else 1.0 / ((1 << self._bits) - 1)

    @property
    def rounds_straight(self) -> bool:
        """Whether color is rounded apart from its alpha, as every integer format holding alpha does but 16-bit TIFF, which stores associated alpha."""
        return self.code_step > 0 and self.values.get("color_mode") in {"RGBA", "BW_A"} and (self.file_format, self._bits) != ("TIFF", 16)

    @property
    def extension(self) -> str | None:
        """Suffix of a still, `.j2c` for a JPEG 2000 codestream, `None` for a movie."""
        return ".j2c" if (self.file_format, self.values.get("jpeg2k_codec")) == ("JPEG2000", "J2K") else EXTENSIONS.get(str(self.file_format))

    # --- [WRITES]

    def members(self, owner: str, /) -> Mapping[str, Value]:
        """Returns the settings by data path from a struct that holds them at `owner`, such as `format` of a File Output node."""
        return {joined(owner, path): value for path, value in self.values.items()}

    def file_output(self, folder: str | Path, name: str = "", /) -> Mapping[str, Value]:
        """Returns the settings of a File Output node that writes this format to a folder, its file names starting with `name`. Braces in both stay as they are."""
        directory, stem = (os.fsdecode(bpy.path.template_escape(os.fspath(part))) for part in (folder, name))
        return {"directory": directory, "file_name": stem, **self.members("format")}

    @contextmanager
    def held(self, settings: bpy.types.ImageFormatSettings, /) -> Generator[Outcome[None]]:
        """Writes the format for the scope. Everything it changed or reset returns on exit, and at once where a setting is refused."""
        with ExitStack() as rollback:
            outcome = write(settings, self.values, scope=rollback).map(lambda _: None)
            if outcome.is_error():
                rollback.close()
            yield outcome


# --- [OPERATIONS] -----------------------------------------------------------------------


def file_format_owner(node: bpy.types.CompositorNodeOutputFile, item: bpy.types.NodeCompositorFileOutputItem | None, /) -> bpy.types.CompositorNodeOutputFile | bpy.types.NodeCompositorFileOutputItem:
    """Select the writer's effective format and render-colorspace settings."""
    return item if item is not None and item.override_node_format and node.format.file_format != "OPEN_EXR_MULTILAYER" else node


def _current(_addon: Addon, context: bpy.types.Context) -> Outcome[Snapshot]:
    """Reads the image settings of the context scene, with those of the encoder while it writes a movie."""
    return context_member(context, bpy.types.Scene).bind(lambda scene: Snapshot.capture(scene, (IMAGE, MOVIE) if scene.render.is_movie_format else (IMAGE,)))


def _applied(_addon: Addon, context: bpy.types.Context, stored: Snapshot) -> Outcome[OperatorResult]:
    return context_member(context, bpy.types.Scene).bind(lambda scene: Finished.of(stored.apply(scene), unchanged="Output format holds preset"))


def _matching(_addon: Addon, context: bpy.types.Context, stored: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
    return context_member(context, bpy.types.Scene).bind(lambda scene: accumulated(value.matches(scene) for value in stored))


# --- [COMPOSITION] ----------------------------------------------------------------------

FORMATS: Final = PresetList(preset=Preset(key="output_formats", decoder=msgspec.json.Decoder(Snapshot)), current=_current, apply=_applied, matches=_matching)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FORMATS", "OutputFormat"]
