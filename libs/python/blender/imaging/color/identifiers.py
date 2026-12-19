"""Canonical OpenColorIO color space identity for file and processor boundaries."""

from expression import NOTHING, Option, option, Some
import PyOpenColorIO


def interop_space(config: PyOpenColorIO.Config, identifier: str, /) -> Option[PyOpenColorIO.ColorSpace]:
    """Resolves a declared Color Interop ID using the preferred OCIO alias or a unique matching space."""
    standard = identifier.removeprefix("blender:")
    identities = {identifier, standard, f"blender:{standard}"} if ":" not in standard else {identifier}

    def declared() -> Option[PyOpenColorIO.ColorSpace]:
        matches = tuple(space for space in config.getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL) if space.getInteropID() in identities)
        match tuple(space for space in matches if space.getInteropID() == identifier), matches:
            case (exact,), _:
                return Some(exact)
            case (), (legacy,):
                return Some(legacy)
            case _:
                return NOTHING

    match identifier:
        case "" | "NONE":
            return NOTHING
        case _:
            return (
                option
                .of_optional(config.getColorSpace(identifier))
                .or_else_with(lambda: option.of_optional(config.getColorSpace(standard)))
                .filter(lambda space: space.getInteropID() in identities)
                .or_else_with(declared)
            )
