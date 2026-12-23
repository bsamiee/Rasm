"""Canonical OpenColorIO color space identity for file and processor boundaries."""

from expression import NOTHING, Option, option, Some
import PyOpenColorIO

# --- [OPERATIONS] -----------------------------------------------------------------------


def interop_space(config: PyOpenColorIO.Config, identifier: str, /) -> Option[PyOpenColorIO.ColorSpace]:
    """Resolves a declared Color Interop ID using the preferred OCIO alias or a unique matching space."""
    standard = identifier.removeprefix("blender:")
    identities = {identifier, standard, f"blender:{standard}"} if ":" not in standard else {identifier}

    def declared() -> Option[PyOpenColorIO.ColorSpace]:
        matches = tuple(space for space in config.getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL) if space.getInteropID() in identities)
        match tuple(space for space in matches if space.getInteropID() == identifier) or matches:
            case (unique,):
                return Some(unique)
            case _:
                return NOTHING

    match identifier:
        case "" | "NONE":
            return NOTHING
        case _:
            return (
                option
                .of_optional(config.getColorSpace(identifier))
                .filter(lambda space: space.getInteropID() in identities)
                .or_else_with(lambda: option.of_optional(config.getColorSpace(standard)).filter(lambda space: space.getInteropID() in identities))
                .or_else_with(declared)
            )


def named_space(config: PyOpenColorIO.Config, name: str, /, *, interop_id: str | None = None) -> Option[PyOpenColorIO.ColorSpace]:
    """Resolves a native OCIO name, alias or role, falling back to an explicit interoperability ID."""
    return option.of_optional(config.getColorSpace(name)).or_else_with(lambda: interop_space(config, name if interop_id is None else interop_id))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["interop_space", "named_space"]
