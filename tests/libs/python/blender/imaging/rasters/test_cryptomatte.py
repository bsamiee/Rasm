"""Cryptomatte coverage and OpenEXR ID manifests."""

import pathlib
import struct
import zlib

from expression import option, Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.rasters.files.cryptomatte import Matte
from rasm.rasters.files.manifests import IdLifetime, IdManifest
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_cryptomatte_clamps_exponents_partitions_views_computes_coverage_and_refuses_bad_manifests(tmp_path: pathlib.Path) -> None:
    """Cryptomatte clamps exponents to [1, 254], splits per-part views, cuts each object to its rectangle, and refuses invalid inputs."""
    clamped_zero, clamped_max = 0x00923456, 0xFF654321
    manifest = '{"floor": "00123456", "hero": "ffe54321"}'

    def ranks(primary: int, secondary: int) -> NDArray[numpy.float32]:
        plane = numpy.zeros((2, 3, 8), dtype=numpy.float32)
        plane.view(numpy.uint32)[0, 0, (0, 2, 4)] = primary, secondary, primary
        plane.view(numpy.uint32)[1, 2, 2] = secondary
        plane[0, 0, (1, 3, 5)] = 0.375, 0.25, 0.125
        plane[1, 2, 3] = 0.625
        return plane

    crypto_path = tmp_path / "crypto.exr"
    (out,) = option.of_optional(OpenImageIO.ImageOutput.create(str(crypto_path))).to_list()

    def spec_for(view_name: str) -> OpenImageIO.ImageSpec:
        spec = OpenImageIO.ImageSpec(3, 2, 8, OpenImageIO.FLOAT)
        spec.channelnames = tuple(f"CryptoObject{rank:02}.{component}" for rank in range(2) for component in "RGBA")
        spec.attribute("name", view_name)
        spec.attribute("view", view_name)
        spec.attribute("cryptomatte/abc1234/name", "CryptoObject")
        spec.attribute("cryptomatte/abc1234/manifest", manifest)
        return spec

    specs = list(map(spec_for, ("left", "right")))
    assert out.open(str(crypto_path), specs)
    assert out.write_image(ranks(clamped_zero, clamped_max))
    assert out.open(str(crypto_path), specs[1], "AppendSubimage")
    assert out.write_image(ranks(clamped_max, clamped_zero))
    assert out.close()

    multi = settled(Multilayer.read(crypto_path))
    mattes = {matte.view: matte for matte in settled(Matte.found(multi, header=multi.parts[0]))}
    assert mattes.keys() == {Some("left"), Some("right")}
    left, right = (mattes[Some(view)] for view in ("left", "right"))
    assert left.ids == {"floor": clamped_zero, "hero": clamped_max}

    expected_left = numpy.array([[0.5, 0, 0], [0, 0, 0]])
    expected_right = numpy.array([[0.25, 0, 0], [0, 0, 0.625]])
    names = frozenset({"floor", "unknown"})
    left_ranks, right_ranks = settled(left.read()), settled(right.read())
    numpy.testing.assert_array_equal(left_ranks.coverage(names), expected_left)
    numpy.testing.assert_array_equal(right_ranks.coverage(names), expected_right)
    assert left_ranks.areas() == pytest.approx({"floor": 0.5 / 6, "hero": 0.875 / 6})
    floor, hero = left_ranks.shown()
    assert (floor.name, floor.origin, hero.name, hero.origin) == ("floor", (0, 0), "hero", (0, 0))
    numpy.testing.assert_array_equal(floor.coverage, [[0.5]])
    numpy.testing.assert_array_equal(hero.coverage, [[0.25, 0, 0], [0, 0, 0.625]])

    bad_header = OpenImageIO.ImageSpec(multi.parts[0])
    bad_header.attribute("cryptomatte/abc1234/manifest", '{"bad": "not8hex!"}')
    assert len(refused(Matte.found(multi, header=bad_header), Reason.UNREADABLE)) == 1

    mv_spec = OpenImageIO.ImageSpec(multi.parts[0])
    mv_spec.attribute("multiView", OpenImageIO.TypeDesc("string[2]"), ["left", "right"])
    mv_multi = Multilayer(path=crypto_path, parts={0: mv_spec})
    assert len(refused(Matte.found(mv_multi, header=multi.parts[0]), Reason.OUTSIDE)) == 1


def test_id_manifest_reads_packed_groups_and_variable_length_deltas(tmp_path: pathlib.Path) -> None:
    """Decode packed ID groups whose deltas cross byte boundaries."""
    groups = ((b"Crypto64", 0, struct.pack("<QBQ", 0x100000001, 0, 1)), (b"Crypto32", 1, struct.pack("<IBI", 0x12345678, 0, 1)), (b"CryptoVar", 2, bytes((0x85, 0x02, 0, 1))))
    payload = struct.pack("<IiBB10sB7siiii", 0, 2, 10, 8, b"asset/hero", 6, b"villain", 1, 0, 1, len(groups)) + b"".join(
        struct.pack("<iB", 1, len(channel)) + channel + struct.pack("<iB4sBI14sI6sBi", 1, 4, b"name", lifetime, 14, b"murmurhash3_32", 6, b"uint32", scheme, 2) + entries + b"\x01"
        for scheme, (channel, lifetime, entries) in enumerate(groups)
    )
    compressed_manifest = struct.pack("<Q", len(payload)) + zlib.compress(payload)
    manifest_spec = OpenImageIO.ImageSpec(2, 2, 3, OpenImageIO.FLOAT)
    manifest_spec.attribute("openexr:compressedIDManifest", OpenImageIO.TypeDesc(f"uint8[{len(compressed_manifest)}]"), numpy.frombuffer(compressed_manifest, dtype=numpy.uint8))
    manifest_multi = Multilayer(path=tmp_path / "manifest.exr", parts={0: manifest_spec})
    (decoded_manifest,) = settled(manifest_multi.id_manifest(0)).to_list()
    assert isinstance(decoded_manifest, IdManifest)
    assert len(decoded_manifest.groups) == 3
    assert decoded_manifest.groups[0].lifetime is IdLifetime.FRAME
    assert decoded_manifest.groups[0].entries[0x100000001] == ("asset/hero",)
    assert decoded_manifest.groups[0].entries[0x100000002] == ("asset/villain",)
    assert decoded_manifest.groups[1].entries[0x12345678] == ("asset/hero",)
    assert decoded_manifest.groups[2].lifetime is IdLifetime.STABLE
    assert decoded_manifest.groups[2].entries[261] == ("asset/hero",)
    assert decoded_manifest.groups[2].entries[262] == ("asset/villain",)
