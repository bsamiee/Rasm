"""OpenEXR files written a band of rows at a time, for images larger than memory."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from mmap import mmap
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Self

from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.rasters.files.formats import Deflate
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, make_folder

# --- [TYPES] ----------------------------------------------------------------------------


class BandFile(msgspec.Struct, frozen=True, eq=False):
    """A full-precision OpenEXR file that takes its rows in bands from the top down and appears at its path once it is whole."""

    path: Path
    stage: Path
    output: OpenImageIO.ImageOutput

    @classmethod
    def open(cls, scope: ExitStack, path: Path, shape: tuple[int, int], channels: tuple[str, ...], attributes: Mapping[str, str], /) -> Outcome[Self]:
        """Starts a file of `shape` rows and columns. What it holds goes with the scope unless it is published."""
        rows, columns = shape
        spec = OpenImageIO.ImageSpec(columns, rows, len(channels), OpenImageIO.FLOAT)
        spec.channelnames, spec.alpha_channel = channels, -1
        for name, text in attributes.items():
            spec.attribute(name, text)
        for name, kind, value in Deflate().attributes:
            spec.attribute(name, kind, value)

        def started(folder: Path, output: OpenImageIO.ImageOutput, /) -> Outcome[Self]:
            held = cls(path, folder / path.name, output)
            scope.callback(output.close)
            return held._answered(done=output.open(str(held.stage), spec)).map(lambda _: held)

        output = option.of_optional(OpenImageIO.ImageOutput.create("openexr")).to_result_with(lambda: Fault.of(Reason.UNWRITABLE, path, OpenImageIO.geterror()))
        hidden = catch(TemporaryDirectory, exception=OSError)
        folder = make_folder(path.parent).bind(lambda parent: hidden(dir=parent, prefix=".", ignore_cleanup_errors=True).map_error(partial(Fault.of, Reason.UNWRITABLE, path)))
        return combined(folder.map(lambda held: Path(scope.enter_context(held))), output).bind(started)

    def write(self, top: int, pixels: NDArray[numpy.float32], /) -> Outcome[None]:
        """Writes a band whose first row is `top`."""
        return self._answered(done=self.output.write_scanlines(top, top + len(pixels), 0, pixels))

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
