"""Real extension sources for archive and isolated installation cases."""

from collections.abc import Callable
from pathlib import Path
from zipfile import ZipFile

from expression.collections import seq
import pytest

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def probe_source() -> Path:
    """Return the unpacked test extension."""
    return Path(__file__).with_name("probe_extension")


@pytest.fixture
def probe_archive(tmp_path: Path, probe_source: Path) -> Callable[[str], Path]:
    """Pack the same extension at the root or beneath a release directory."""

    def packed(prefix: str) -> Path:
        destination = tmp_path / "probe.zip"
        with ZipFile(destination, "w") as archive:

            def write(source: Path) -> None:
                archive.write(source, Path(prefix) / source.name)

            seq.iter(write)(source for source in probe_source.iterdir() if source.suffix in {".py", ".toml"})
        return destination

    return packed
