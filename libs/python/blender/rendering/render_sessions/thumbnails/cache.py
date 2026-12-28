"""Thumbnails kept in GPU memory and on disk, each under a hash of what it was drawn from."""

from collections.abc import Hashable
from contextlib import nullcontext
from pathlib import Path
from typing import Final, Self

import bpy
from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.registration.resources import Resource
from rasm.datablocks.ids.references import IdReference
from rasm.editors.drawing.textures import TextureCache
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import remove_file
from rasm.records.hashes import ContentHash
from rasm.render_sessions.previews.fingerprints import content_fingerprint
from rasm.render_sessions.thumbnails.settings import NODE_PREVIEWS
from rasm.render_sessions.thumbnails.targets import Editor, PreviewTarget

# --- [VALUES] ---------------------------------------------------------------------------

THUMBNAIL_SUFFIX: Final = ".exr"

# --- [TYPES] ----------------------------------------------------------------------------


class Cell(msgspec.Struct, frozen=True, kw_only=True):
    """Thumbnail drawn beside a node, with the name of the output it shows."""

    node: str
    key: Hashable
    label: str


class ThumbnailCache:
    """Pictures of one registration, what each editor on screen shows, and the content every target was last read with."""

    __slots__ = ("cells", "contents", "environments", "folder", "textures")

    def __init__(self, folder: Path) -> None:
        """Starts with the files an earlier session left in the folder."""
        self.folder = folder
        self.textures: TextureCache[Option[float]] = TextureCache()
        self.cells: dict[Editor, tuple[Cell, ...]] = {}
        self.contents: dict[PreviewTarget, tuple[int, Hashable]] = {}
        self.environments: dict[IdReference[bpy.types.Image], Option[ContentHash]] = {}

    def reset(self) -> Self:
        """Drops what named blocks of the previous file, keeping every picture."""
        self.cells, self.contents, self.environments = {}, {}, {}
        return self

    def environment(self, image: bpy.types.Image) -> Outcome[Option[ContentHash]]:
        """Hashes a studio light image once per file."""
        handle = IdReference.of(image)
        match self.environments.get(handle):
            case None:
                return content_fingerprint(image).map(lambda key: self.environments.setdefault(handle, key))
            case key:
                return Ok(key)

    # --- [FILES]

    def path(self, key: ContentHash) -> Path:
        """Returns the file a content hash is stored in."""
        return self.folder / f"{key.hex()}{THUMBNAIL_SUFFIX}"

    def paths(self) -> Outcome[tuple[Path, ...]]:
        """Lists the stored files, oldest use first."""

        def listed() -> tuple[Path, ...]:
            return tuple(sorted((path for path in self.folder.iterdir() if path.suffix == THUMBNAIL_SUFFIX), key=lambda path: path.stat().st_mtime))

        return catch(listed, exception=OSError)().or_else_with(lambda error: Ok(()) if isinstance(error, FileNotFoundError) else Error(Fault.of(Reason.UNREADABLE, self.folder, error)))

    def trimmed(self, limit: int) -> Outcome[None]:
        """Removes the files used longest ago past a limit."""
        return self.paths().bind(lambda paths: accumulated(map(remove_file, paths[:-limit]))).map(lambda _: None)


# --- [COMPOSITION] ----------------------------------------------------------------------

THUMBNAILS: Final = Resource[ThumbnailCache](made=lambda identity: nullcontext(ThumbnailCache(identity.folder / NODE_PREVIEWS.key)), renewed=Some(ThumbnailCache.reset))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
