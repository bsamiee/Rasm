"""Image files written a band of rows at a time, for images larger than memory."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from mmap import mmap
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Final, Self

from expression import Error, Ok, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.images import tagged_output, Tags
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, make_folder

# --- [VALUES] ---------------------------------------------------------------------------

_LOSSLESS: Final = Storage(compression=Some(Deflate()))

# --- [TYPES] ----------------------------------------------------------------------------


class BandFile(msgspec.Struct, frozen=True, eq=False):
    """An image file that takes its rows in bands from the top down and appears at its path once it is whole."""

    path: Path
    stage: Path
    output: OpenImageIO.ImageOutput
    storage: Storage

    @classmethod
    def open(
        cls,
        scope: ExitStack,
        path: Path,
        shape: tuple[int, int],
        channels: tuple[str, ...],
        attributes: Mapping[str, str | float],
        /,
        *,
        storage: Storage = _LOSSLESS,
        colorspace: str = PyOpenColorIO.ROLE_DATA,
        config: PyOpenColorIO.Config | None = None,
    ) -> Outcome[Self]:
        """Starts a file of `shape` rows and columns in the format its path names, straight pixels at full precision unless `storage` says otherwise. What it holds goes with the scope unless it is published."""
        rows, columns = shape

        def started(folder: Path, prepared: tuple[OpenImageIO.ImageOutput, Tags], /) -> Outcome[Self]:
            output, tags = prepared
            spec = OpenImageIO.ImageSpec(columns, rows, len(channels), OpenImageIO.TypeDesc(storage.depth.basetype))
            spec.channelnames, spec.alpha_channel = channels, channels.index("A") if "A" in channels else -1
            for name, value in attributes.items():
                spec.attribute(name, value)
            for name, kind, value in tags:
                spec.attribute(name, kind, value)
            held = cls(path, folder / path.name, output, storage)
            scope.callback(output.close)
            return held._answered(done=output.open(str(held.stage), spec)).map(lambda _: held)

        prepared = tagged_output(path, colorspace, len(channels), storage, config or PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest"), straight=True)
        hidden = catch(TemporaryDirectory, exception=OSError)
        folder = make_folder(path.parent).bind(lambda parent: hidden(dir=parent, prefix=".", ignore_cleanup_errors=True).map_error(partial(Fault.of, Reason.UNWRITABLE, path)))
        return combined(folder.map(lambda held: Path(scope.enter_context(held))), prepared).bind(started)

    def write(self, top: int, pixels: NDArray[numpy.float32], /) -> Outcome[None]:
        """Writes a band whose first row is `top`."""
        return self._answered(done=self.output.write_scanlines(top, top + len(pixels), 0, self.storage.stored(pixels, straight=True)))

    def publish(self, blank: str = "", text: str = "", /) -> Outcome[Path]:
        """Closes the file and puts it at its path, `text` in place of an equally long `blank` its header held until the texels were known."""

        def restated(target: Path, /) -> None:
            if blank:
                with self.stage.open("r+b") as stream, mmap(stream.fileno(), 0) as content:
                    start = content.find(blank.encode())
                    content[start : start + len(blank)] = text.encode()
            self.stage.replace(target)

        return self._answered(done=self.output.close()).bind(lambda _: atomic_write(self.path, lambda target: Ok(restated(target))))

    def _answered(self, *, done: bool) -> Outcome[None]:
        return Ok(None) if done else Error(Fault.of(Reason.UNWRITABLE, self.path, self.output.geterror()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BandFile"]
