"""Load MaterialX documents and resolve assets relative to their authoring scope."""

from collections.abc import Mapping
from functools import cache
from pathlib import Path
from types import MappingProxyType

from expression.collections import seq
from MaterialX import getDefaultDataLibraryFolders, getDefaultDataSearchPath
from MaterialX.PyMaterialXCore import createDocument, Document, LinearUnitConverter, ValueElement
from MaterialX.PyMaterialXFormat import FilePath, FileSearchPath, loadLibraries, readFromXmlFileBase, XmlReadOptions
from MaterialX.PyMaterialXGenShader import getUdimCoordinates
import numpy

# --- [OPERATIONS] -----------------------------------------------------------------------


def search_path(search: tuple[Path, ...] = (), /) -> FileSearchPath:
    """Searches supplied folders before the MaterialX data path."""
    paths = getDefaultDataSearchPath()
    seq.iter(lambda folder: paths.prepend(str(folder.resolve())))(reversed(search))
    return paths


@cache
def data_library() -> Document:
    """Returns the shared MaterialX data library. Copy it to edit its definitions."""
    library = createDocument()
    loadLibraries(getDefaultDataLibraryFolders(), search_path(), library)
    return library


@cache
def length_units() -> Mapping[str, float]:
    """Returns the meters in each MaterialX unit of distance."""
    distance = next(kind for kind in data_library().getUnitTypeDefs() if kind.getName() == "distance")
    return MappingProxyType({name: float(numpy.format_float_positional(numpy.float32(scale))) for name, scale in LinearUnitConverter.create(distance).getUnitScale().items()})


def read_document(path: str | Path, /, *, search: tuple[Path, ...] = (), library: Document | None = None) -> Document:
    """Reads a MaterialX document with source-relative XIncludes and their provenance."""

    def included(held: Document, name: FilePath, paths: FileSearchPath, options: XmlReadOptions) -> None:
        found = paths.find(name).getNormalized()
        options.parentXIncludes = [found.asString(), *options.parentXIncludes]
        readFromXmlFileBase(held, found, paths, options)

    source, location = createDocument(), Path(path).resolve()
    options = XmlReadOptions()
    options.readXIncludeFunction = included
    readFromXmlFileBase(source, str(location), search_path((location.parent, *search)), options)
    source.setDataLibrary(data_library() if library is None else library)
    return source


def resolved_filename(port: ValueElement, paths: FileSearchPath, /, *, tile: int | None = None) -> str:
    """Resolves a filename using its source document, file prefix and optional tile."""
    value = port.getValueString()
    if not value:
        return value
    resolver = port.createStringResolver()
    if FilePath(value).isAbsolute():
        resolver.setFilePrefix("")
    if tile is not None:
        (uv,) = getUdimCoordinates([str(tile)])
        resolver.setUdimString(str(tile))
        resolver.setUvTileString(f"u{int(uv[0]) + 1}_v{int(uv[1]) + 1}")
    local = FileSearchPath()
    folder = Path(port.getActiveSourceUri()).parent
    local.append(str(folder))
    local.append(paths)
    found = local.find(port.getResolvedValueString(resolver))
    return str((folder / found.asString()).resolve())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["data_library", "length_units", "read_document", "resolved_filename", "search_path"]
