"""Native image color tags and source identity."""

import os
from typing import Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import msgspec.structs
import PyOpenColorIO

from rasm.datablocks.errors import attempt
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.rasters.color.identifiers import named_space
from rasm.rasters.color.processors import called, color_space, WorkingSpace
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type AlphaMode = Literal["STRAIGHT", "PREMUL", "CHANNEL_PACKED", "NONE"]


class ImageTag(msgspec.Struct, frozen=True, kw_only=True):
    """Image interpretation and scene working space at the time of capture."""

    colorspace: str
    is_data: bool
    interop_id: str
    alpha_mode: AlphaMode
    working_space: str
    working_space_interop_id: str

    @classmethod
    def of(cls, image: bpy.types.Image, /) -> Outcome[Self]:
        """Reads the native interpretation of a single-layer image."""
        available = image.source != "VIEWER" and (image.has_data or all(image.size))
        if image.source == "VIEWER" or image.type == "MULTILAYER":
            return Error(Fault.of(Reason.UNMET, image, member="single-layer input image"))
        return Ok(cls.from_settings(image)) if available else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))

    @classmethod
    def from_settings(cls, image: bpy.types.Image, /) -> Self:
        """Reads initialized native color settings without acquiring image pixels."""
        settings, space = image.colorspace_settings, bpy.data.colorspace
        return cls(
            colorspace=settings.name,
            is_data=is_data(settings),
            interop_id=settings.interop_id,
            alpha_mode=image.alpha_mode,
            working_space=space.working_space,
            working_space_interop_id=space.working_space_interop_id,
        )

    def resolved(self, config: PyOpenColorIO.Config, /) -> Outcome[PyOpenColorIO.ColorSpace]:
        """Resolves the native input space using its interoperability identifier and name."""
        return WorkingSpace(name=self.colorspace, interop_id=None if self.interop_id in {"", "NONE"} else self.interop_id).resolved(config)


class Tag(msgspec.Struct, frozen=True, kw_only=True):
    """Changes to an image's native source and color interpretation."""

    space: Option[str] = NOTHING
    alpha: Option[AlphaMode] = NOTHING
    view_as_render: Option[bool] = NOTHING
    sequence: bool = False

    def members(self) -> dict[RnaPath, Value]:
        """Collect only the requested changes to the image."""
        return {
            key: value
            for key, requested in (
                (("source",), Some("SEQUENCE") if self.sequence else NOTHING),
                (("colorspace_settings", "name"), self.space),
                (("alpha_mode",), self.alpha),
                (("use_view_as_render",), self.view_as_render),
            )
            for value in requested.to_list()
        }

    def applied(self, image: bpy.types.Image) -> Outcome[None]:
        """Set the source before assigning a color space that needs loaded pixels."""
        members = self.members()
        settings = image.colorspace_settings
        if self.space.is_none() or has_colorspace(image):
            return assigned(image, members)
        name = members.pop(("colorspace_settings", "name"))
        return assigned(image, members).bind(lambda _: attempt(settings, setattr, settings, "name", name))

    def matches(self, image: bpy.types.Image, path: str, /) -> bool:
        """Compares the file source and its requested interpretation."""
        match is_tiled(path), self.sequence, image.source:
            case (True, False, "TILED") | (False, True, "SEQUENCE") | (False, False, "FILE" | "MOVIE"):
                return bool(image.filepath) and path_key(path) == path_key(image.filepath, image.library) and (self.space.is_none() or has_colorspace(image)) and not differing(image, self.members())
            case _:
                return False


# --- [OPERATIONS] -----------------------------------------------------------------------


def is_tiled(path: str, /) -> bool:
    """Recognize Blender tile placeholders in the filename."""
    return any(token in bpy.path.basename(path) for token in ("<UDIM>", "<UVTILE>"))


def path_key(path: str, library: bpy.types.Library | None = None, /) -> str:
    """Resolve image paths relative to their owning library."""
    return os.path.normcase(os.path.realpath(bpy.path.abspath(path, library=library)))


def has_colorspace(image: bpy.types.Image, /) -> bool:
    """Determine whether Blender can read the input color space."""
    return image.colorspace_settings.interop_id != "NONE" or image.has_data or all(image.size)


def is_data(settings: bpy.types.ColorManagedInputColorspaceSettings, /) -> bool:
    """Whether the host treats the selected colorspace as data."""
    return settings.is_data or named_space(PyOpenColorIO.GetCurrentConfig(), settings.name).filter(PyOpenColorIO.ColorSpace.isData).is_some()


def image_tag(tag: Tag, config: PyOpenColorIO.Config | None = None) -> Outcome[Tag]:
    """Resolves a space alias, role or interop identifier to a native enum name."""
    return tag.space.map(
        lambda name: (
            (Ok(config) if config is not None else called(PyOpenColorIO.GetCurrentConfig, name))
            .bind(lambda current: color_space(current, name))
            .map(lambda space: msgspec.structs.replace(tag, space=Some(space.getName())))
        )
    ).default_value(Ok(tag))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AlphaMode", "ImageTag", "Tag", "has_colorspace", "image_tag", "is_data", "is_tiled"]
