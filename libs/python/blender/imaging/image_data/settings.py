"""Source, color space and alpha of an image."""

import os
from typing import Final, Literal, Self
import warnings

import bpy
from expression import Ok
import msgspec
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, write
from rasm.rasters.color.processors import color_space, named_space, ocio_call
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

AWAITED: Final = "awaited"
_COLORSPACE: Final = "colorspace_settings.name"

# --- [TYPES] ----------------------------------------------------------------------------


class ImageSettings(msgspec.Struct, frozen=True, kw_only=True):
    """How Blender reads an image, `None` leaving what it chose from the file.

    `colorspace` is a name, alias, role or interop ID of the active OpenColorIO configuration. `source` states a sequence, which no path does.
    `missing_ok` keeps an image for a file that is gone, which names its path until somebody finds the file. The first frame of a sequence can always be missing.
    `awaited` says that a program writes the frames, so that none being there yet is no fault.
    """

    colorspace: str | None = None
    alpha_mode: Literal["STRAIGHT", "PREMUL", "CHANNEL_PACKED", "NONE"] | None = None
    use_view_as_render: bool | None = None
    source: Literal["SEQUENCE"] | None = None
    missing_ok: bool = False
    awaited: bool = False

    @classmethod
    def of(cls, image: bpy.types.Image, /) -> Self:
        """Reads the settings Blender reads an image by."""
        space = image.colorspace_settings
        return cls(colorspace=portable_space(space.name, space.interop_id), alpha_mode=image.alpha_mode, source="SEQUENCE" if image.source == "SEQUENCE" else None)

    def apply(self, image: bpy.types.Image, /) -> Outcome[None]:
        """Writes the settings, the color space of an image nothing could read yet without asking for the one before."""

        def written(members: dict[str, Value]) -> Outcome[object]:
            if self.awaited:
                image[AWAITED] = True
            if _COLORSPACE not in members or has_colorspace(image):
                return write(image, members)
            settings, space = image.colorspace_settings, members.pop(_COLORSPACE)
            return write(image, members).bind(lambda _: bpy_call(settings, setattr, settings, "name", space))

        return self._members().bind(written).map(lambda _: None)

    def holds(self, image: bpy.types.Image, /) -> Outcome[bool]:
        """Whether an image has these settings, whatever it reads."""
        return self._members().map(lambda members: not differing(image, members))

    def matches(self, image: bpy.types.Image, path: str, /) -> Outcome[bool]:
        """Whether an image reads the file at a path under these settings."""
        match is_tiled(path), self.source, image.source:
            case (True, None, "TILED") | (False, "SEQUENCE", "SEQUENCE") | (False, None, "FILE" | "MOVIE"):
                same = bool(image.filepath) and path_key(path) == path_key(image.filepath, image.library) and (self.colorspace is None or has_colorspace(image))
                return self.holds(image) if same else Ok(False)
            case _:
                return Ok(False)

    def _members(self) -> Outcome[dict[str, Value]]:
        def stated(space: str | None) -> dict[str, Value]:
            members = (("source", self.source), (_COLORSPACE, space), ("alpha_mode", self.alpha_mode), ("use_view_as_render", self.use_view_as_render))
            return {path: value for path, value in members if value is not None}

        if (name := self.colorspace) is None:
            return Ok(stated(None))
        return ocio_call(PyOpenColorIO.GetCurrentConfig, name).bind(lambda active: color_space(active, name)).map(PyOpenColorIO.ColorSpace.getName).map(stated)


# --- [OPERATIONS] -----------------------------------------------------------------------


def is_tiled(path: str, /) -> bool:
    """Whether a path names a tile by a placeholder."""
    return any(token in bpy.path.basename(path) for token in ("<UDIM>", "<UVTILE>"))


def path_key(path: str, library: bpy.types.Library | None = None, /) -> str:
    """Returns one spelling for every path to a file."""
    return os.path.normcase(os.path.realpath(bpy.path.abspath(path, library=library)))


def has_colorspace(image: bpy.types.Image, /) -> bool:
    """Whether Blender knows the color space, which it reads from the header as it loads a file. Pixels are decoded for a file that had none to read then."""
    settings = image.colorspace_settings
    with warnings.catch_warnings(action="ignore"):
        return settings.interop_id != "NONE" or bool(str(settings.name)) or all(image.size)


def portable_space(name: str, interop_id: str, /) -> str | None:
    """Returns the identifier other color configurations know a space of the active one by, else its name in this one, `None` for a space without either."""
    shared = named_space(PyOpenColorIO.GetCurrentConfig(), interop_id).filter(lambda found: found.getName() == name).is_some()
    return interop_id if shared else name or None


def is_data(settings: bpy.types.ColorManagedInputColorspaceSettings, /) -> bool:
    """Whether a color space holds data. Blender's own flag knows the data role and no other data space."""
    return settings.is_data or named_space(PyOpenColorIO.GetCurrentConfig(), settings.name).filter(PyOpenColorIO.ColorSpace.isData).is_some()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ImageSettings"]
