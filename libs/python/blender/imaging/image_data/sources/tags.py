"""Color interpretation, alpha and source identity of native images."""

import os
from typing import Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import msgspec.structs
import PyOpenColorIO

from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.rasters.color.processors import called, color_space
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ---------------------------------------------------------------------------

type AlphaMode = Literal["STRAIGHT", "PREMUL", "CHANNEL_PACKED", "NONE"]


class ImageTag(msgspec.Struct, frozen=True, kw_only=True):
    """Host color-management and working-space metadata read from a `bpy.types.Image` and `bpy.data.colorspace`."""

    colorspace: str
    is_data: bool
    interop_id: str
    alpha_mode: AlphaMode
    working_space: str
    working_space_interop_id: str

    @classmethod
    def of(cls, image: bpy.types.Image, /) -> Outcome[Self]:
        """Reads host color-management tags for a single-layer image, refusing `MULTILAYER` images with `UNMET`."""
        if image.type == "MULTILAYER":
            return Error(Fault.of(Reason.UNMET, image, member="single-layer image"))
        settings = image.colorspace_settings
        file_space = bpy.data.colorspace
        return Ok(
            cls(
                colorspace=settings.name,
                is_data=settings.is_data,
                interop_id=str(settings.interop_id),
                alpha_mode=image.alpha_mode,
                working_space=str(file_space.working_space),
                working_space_interop_id=file_space.working_space_interop_id,
            )
        )


class Tag(msgspec.Struct, frozen=True, kw_only=True):
    """Requested host image settings, omitted fields leaving existing image settings untouched."""

    space: Option[str] = NOTHING
    alpha: Option[AlphaMode] = NOTHING
    view_as_render: Option[bool] = NOTHING
    sequence: bool = False

    def members(self) -> dict[RnaPath, Value]:
        """Native assignments in the order Blender applies them."""
        return dict[RnaPath, Value]((
            *(((("source",), "SEQUENCE"),) if self.sequence else ()),
            *((("colorspace_settings", "name"), name) for name in self.space.to_list()),
            *((("alpha_mode",), alpha) for alpha in self.alpha.to_list()),
            *((("use_view_as_render",), shown) for shown in self.view_as_render.to_list()),
        ))

    def applied(self, image: bpy.types.Image) -> Outcome[None]:
        """Writes requested native members in host order, letting Blender validate colorspace names."""
        return assigned(image, self.members())

    def matches(self, image: bpy.types.Image, path: str, /) -> bool:
        """Whether a file image holds the requested source and specified interpretation."""
        match is_tiled(path), self.sequence, image.source:
            case (True, False, "TILED") | (False, True, "SEQUENCE") | (False, False, "FILE" | "MOVIE"):
                return bool(image.filepath) and path_key(path) == path_key(image.filepath, image.library) and not differing(image, self.members())
            case _:
                return False


def is_tiled(path: str, /) -> bool:
    """Whether the filename contains a Blender tile token."""
    return any(token in bpy.path.basename(path) for token in ("<UDIM>", "<UVTILE>"))


def path_key(path: str, library: bpy.types.Library | None = None, /) -> str:
    """Canonical path for comparing local or linked files."""
    return os.path.normcase(os.path.realpath(bpy.path.abspath(path, library=library)))


def image_tag(tag: Tag, config: PyOpenColorIO.Config | None = None) -> Outcome[Tag]:
    """Resolves OCIO roles, aliases and interop identifiers to the canonical name Blender stores on an image."""
    return tag.space.map(
        lambda name: (
            (Ok(config) if config is not None else called(PyOpenColorIO.GetCurrentConfig, name))
            .bind(lambda current: color_space(current, name))
            .map(lambda space: msgspec.structs.replace(tag, space=Some(space.getName())))
        )
    ).default_value(Ok(tag))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["AlphaMode", "ImageTag", "Tag", "image_tag", "is_tiled", "path_key"]
