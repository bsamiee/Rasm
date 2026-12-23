"""Load MaterialX documents and resolve assets relative to their authoring scope."""

from functools import cache
from importlib import import_module
from pathlib import Path

from expression.collections import seq
from MaterialX.PyMaterialXCore import createDocument, Document, ValueElement
from MaterialX.PyMaterialXFormat import FilePath, FileSearchPath, loadLibraries, readFromXmlFileBase, XmlReadOptions
from MaterialX.PyMaterialXGenShader import getUdimCoordinates

# --- [OPERATIONS] -----------------------------------------------------------------------


def materialx_search(search: tuple[Path, ...] = (), /) -> FileSearchPath:
    """Searches supplied folders before the MaterialX data path."""
    paths: FileSearchPath = import_module("MaterialX.main").getDefaultDataSearchPath()
    seq.iter(lambda folder: paths.prepend(FilePath(str(folder.resolve()))))(reversed(search))
    return paths


@cache
def materialx_library() -> Document:
    """Returns the shared MaterialX data library. Copy it to edit its definitions."""
    library = createDocument()
    folders: list[str] = import_module("MaterialX.main").getDefaultDataLibraryFolders()
    loadLibraries(tuple(map(FilePath, folders)), materialx_search(), library)
    return library


def materialx_document(path: str | Path, /, *, search: tuple[Path, ...] = (), library: Document | None = None) -> Document:
    """Reads a MaterialX document with source-relative XIncludes and their provenance."""

    def included(held: Document, name: FilePath, paths: FileSearchPath, options: XmlReadOptions) -> None:
        found = paths.find(name).getNormalized()
        options.parentXIncludes = [found.asString(), *options.parentXIncludes]
        readFromXmlFileBase(held, found, paths, options)

    source, location = createDocument(), Path(path).resolve()
    options = XmlReadOptions()
    options.readXIncludeFunction = included
    readFromXmlFileBase(source, FilePath(str(location)), materialx_search((location.parent, *search)), options)
    source.setDataLibrary(materialx_library() if library is None else library)
    return source


def materialx_filename(port: ValueElement, paths: FileSearchPath, /, *, tile: int | None = None) -> str:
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
    local.append(FilePath(str(folder)))
    local.append(paths)
    found = local.find(FilePath(port.getResolvedValueString(resolver)))
    return str((folder / found.asString()).resolve())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["materialx_document", "materialx_filename", "materialx_library", "materialx_search"]
