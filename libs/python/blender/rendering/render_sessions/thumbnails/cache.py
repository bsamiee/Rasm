"""Thumbnail textures, image files, and publication for current editor demands."""

from collections.abc import Callable, Hashable
from contextlib import nullcontext
from functools import partial
import os
from pathlib import Path
from typing import Final

from expression import Error, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
from rasm.render_sessions.thumbnails.settings import NODE_PREVIEWS

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import Resource
from rasm.editors.drawing.handlers import Signal
from rasm.editors.resources.textures import Textures
from rasm.nodes.graphs.topology import Graph
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import remove_file
from rasm.records.hashes import ContentHash
from rasm.render_sessions.previews.capture import Readback
from rasm.render_sessions.previews.lighting import PreviewLighting
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.thumbnails.nodes import rendered
from rasm.render_sessions.thumbnails.targets import Editor, PreviewTarget

# --- [VALUES] ---------------------------------------------------------------------------

THUMBNAIL_SUFFIX: Final = ".exr"
THUMBNAIL_SUFFIXES: Final[tuple[str, *tuple[str, ...]]] = (THUMBNAIL_SUFFIX, *(suffix for row in Format.writable() for suffix in row.suffixes))
NODE_TEXTURES: Final = Resource[Textures[Option[float]]](made=lambda _identity: nullcontext(Textures()))

# --- [TYPES] ----------------------------------------------------------------------------


class Cell(msgspec.Struct, frozen=True, kw_only=True):
    """Node thumbnail cell."""

    node: str
    key: Hashable
    label: str


class NodeState:
    """Per-package target demands and editor cells."""

    __slots__ = ("cells", "demands")

    def __init__(self) -> None:
        """Holds no demand or cell."""
        self.demands: dict[PreviewTarget, Hashable] = {}
        self.cells: dict[Editor, tuple[Cell, ...]] = {}


NODE_STATES: Final = Resource[NodeState](made=lambda _identity: nullcontext(NodeState()), renewed=Some(lambda _held: NodeState()))

# --- [OPERATIONS] -----------------------------------------------------------------------


def thumbnail_folder(identity: Identity) -> Path:
    """Folder holding an extension's stored thumbnails."""
    return identity.folder / NODE_PREVIEWS.key


def thumbnail_paths(identity: Identity) -> Outcome[tuple[Path, ...]]:
    """Stored thumbnail files of an extension."""
    folder = thumbnail_folder(identity)
    return catch(lambda: tuple(path for path in folder.iterdir() if path.suffix == THUMBNAIL_SUFFIX), exception=OSError)().or_else_with(
        lambda error: Ok(()) if isinstance(error, FileNotFoundError) else Error(Fault.of(Reason.UNREADABLE, folder, error))
    )


def thumbnail_file(identity: Identity, key: ContentHash) -> Path:
    """File storing the thumbnail of a content hash."""
    return thumbnail_folder(identity) / f"{key.hex()}{THUMBNAIL_SUFFIX}"


def cache_thumbnail(
    preview: PreviewScene,
    signal: Signal,
    identity: Identity,
    target: PreviewTarget,
    demand: Hashable,
    size: int,
    kept: frozenset[Hashable],
    limit: int,
    lighting: PreviewLighting,
    world: Graph,
    config: PyOpenColorIO.Config,
    view: DisplayView,
) -> Outcome[None]:
    """Publishes a rendered target while its demand is current, preserving its uniform value."""
    state, textures = NODE_STATES[identity], NODE_TEXTURES[identity]
    name = identity.identifier(PreviewScene.value)

    def pruned() -> Outcome[None]:
        return (
            thumbnail_paths(identity)
            .bind(lambda paths: catch(lambda: sorted(paths, key=lambda path: path.stat().st_mtime), exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, thumbnail_folder(identity))))
            .bind(lambda found: accumulated(remove_file(path) for path in found[:-limit]))
            .map(lambda _: None)
        )

    def published(plane: NDArray[numpy.float32], number: Option[float], saved: Callable[[], Outcome[None]]) -> Outcome[None]:
        return textures.stored(demand, plane, limit, kept, metadata=number).bind(lambda _: signal.fired()).bind(lambda _: saved()) if state.demands.get(target) == demand else Ok(None)

    def stored(readback: Readback) -> Outcome[None]:
        number = readback.uniform

        def written_file() -> Outcome[None]:
            if not isinstance(demand, bytes):
                return Ok(None)
            header = OpenImageIO.ImageSpec()
            seq.iter(lambda held: header.attribute(name, held))(number.to_list())
            return (
                ImageFile(pixels=readback.plane, colorspace=readback.colorspace, header=header)
                .written(thumbnail_file(identity, demand), Storage(depth=Depth.HALF), {}, config)
                .bind(lambda _: pruned())
            )

        return published(readback.plane, number, written_file)

    def evaluated() -> Outcome[None]:
        return rendered(identity, preview, target, size, lighting, world).bind(lambda readback: readback.formed(view, config)).bind(stored)

    def restored(path: Path, image: ImageFile) -> Outcome[None]:
        number = option.of_optional(try_downcast(float, image.header.getattribute(name)))
        return published(image.pixels, number, lambda: catch(os.utime, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNWRITABLE, path)))

    match demand:
        case _ if state.demands.get(target) != demand or demand in textures.held:
            return Ok(None)
        case bytes() if (path := thumbnail_file(identity, demand)).is_file():
            return read_file(path, config).to_option().map(lambda image: restored(path, image)).default_with(evaluated)
        case _:
            return evaluated()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
