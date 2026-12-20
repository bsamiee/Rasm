"""Image IO, storage/DWA headroom, layered TIFF documents, Linear Raw DNGs, multilayer EXRs, and Cryptomatte."""

from contextlib import closing
import itertools
import math
import pathlib
import struct
import sys
import zlib

from expression import NOTHING, Ok, option, Some
import numpy
from numpy.typing import NDArray
import OpenEXR
import OpenImageIO
import psdtags
import PyOpenColorIO
import pytest
import tifffile

from rasm.rasters.color.processors import basis, REC709_SCENE
from rasm.rasters.files import formats, images
from rasm.rasters.files.buffers import Coding, Depth
from rasm.rasters.files.cryptomatte import Matte
from rasm.rasters.files.documents import Document, LayerGroup, LinearRaw, PixelLayer
from rasm.rasters.files.formats import Codec, Deflate, Format, Plain, Storage
from rasm.rasters.files.images import ImageFile, read_codes, read_file
from rasm.rasters.files.manifests import IdLifetime, IdManifest
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.rasters.geometry.lenses import Optics
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

if sys.platform == "darwin":
    from rasm.textures.materialx.rendering import baked

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STORAGE_AND_FORMATS]


def test_dwa_margin_piecewise_seam_at_50_and_storage_headroom_clipping() -> None:
    """Dwa.margin follows the exact piecewise formula across level 50 and Storage clips HALF by margin."""
    assert tuple(formats.Dwa(level=level).margin for level in (0, 45, 50, 51, 100)) == (2048, 3488, 3648, 3752, 10024)

    extreme = numpy.array([[[-1e5, 0.5, 1e5, 1.0]]], dtype=numpy.float32)
    half_plain = settled(Storage(depth=Depth.HALF).stored(extreme))
    numpy.testing.assert_array_equal(half_plain, [[[-65504.0, 0.5, 65504.0, 1.0]]])

    dwa50 = formats.Dwa(level=50)
    half_dwa = settled(Storage(depth=Depth.HALF, compression=Some(dwa50)).stored(extreme))
    bound = 65504.0 - dwa50.margin
    numpy.testing.assert_array_equal(half_dwa, [[[-bound, 0.5, bound, 1.0]]])

    assert settled(Storage(depth=Depth.FLOAT).stored(extreme)) is extreme


def test_format_resolution_depth_validation_and_compressions(tmp_path: pathlib.Path) -> None:
    """Format resolves writable suffixes, refuses unsupported extensions and depths, and lists valid codecs."""
    png = settled(Format.of(tmp_path / "shot.png"))
    exr = settled(Format.of(tmp_path / "shot.exr"))
    assert (png.name, exr.name) == ("png", "openexr")
    assert (settled(png.stored(Depth.UINT8)), settled(exr.stored(Depth.HALF))) == (Depth.UINT8, Depth.HALF)
    assert any(isinstance(c, Deflate) for c in png.compressions)
    assert any(isinstance(c, formats.Dwa) for c in exr.compressions)
    for codec, lossy in ((Codec.HTJ2K256, False), (Codec.ZSTD, False), (Codec.PIZ, False), (Codec.PXR24, True)):
        assert Plain(codec=codec).lossy is lossy

    refused(png.stored(Depth.FLOAT), Reason.OUTSIDE)
    refused(Format.of(tmp_path / "shot.not_a_real_format"), Reason.OUTSIDE)


# --- [IMAGE_FILE_IO]


def test_image_file_roundtrips_png_and_exr_with_tags_untagged_fallback_channels_and_codes(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """ImageFile writes CICP/colorInteropID tags, falls back via UNTAGGED roles, slices channels, and reads native codes."""
    plane = numpy.array([[[0.2, 0.4, 0.6, 1.0], [0.5, 0.25, 0.125, 0.5]], [[0.8, 0.2, 0.1, 0.0], [1.0, 0.5, 0.0, 1.0]]], dtype=numpy.float32)

    png_path = tmp_path / "display.png"
    display_img = ImageFile(pixels=plane, colorspace="sRGB - Display")
    settled(display_img.written(png_path, Storage(depth=Depth.UINT8, coding=Coding.ROUNDED), {"Artist": "Rasm"}, ocio_config))

    reloaded_png = settled(read_file(png_path, ocio_config))
    assert reloaded_png.colorspace == "sRGB Encoded Rec.709 (sRGB)"
    assert reloaded_png.header.get_string_attribute("Artist") == "Rasm"
    assert tuple(reloaded_png.header.getattribute("CICP")) == (1, 13, 0, 1)

    assert settled(read_file(png_path, ocio_config, channels=Some(()))).pixels.shape == (*plane.shape[:2], 0)
    swapped = settled(read_file(png_path, ocio_config, channels=Some((2, 0)))).pixels
    numpy.testing.assert_array_equal(swapped, reloaded_png.pixels[..., (2, 0)])
    numpy.testing.assert_allclose(swapped[0, 0], plane[0, 0, (2, 0)], atol=1.0 / 255.0)

    (codes,) = settled(read_codes(png_path)).to_list()
    assert codes.dtype == numpy.uint8
    numpy.testing.assert_array_equal(codes[1, 0], [204, 51, 26, 0])

    exr_path = tmp_path / "scene.exr"
    hdr_plane = numpy.full((3, 5, 3), (2.5, 0.18, 0.05), dtype=numpy.float32)
    settled(ImageFile(pixels=hdr_plane, colorspace=REC709_SCENE).written(exr_path, Storage(depth=Depth.FLOAT, compression=Some(Deflate())), {}, ocio_config))
    reloaded_exr = settled(read_file(exr_path, ocio_config))
    assert reloaded_exr.header.get_string_attribute("colorInteropID")
    numpy.testing.assert_allclose(reloaded_exr.pixels, hdr_plane, atol=1e-6)
    assert settled(read_codes(exr_path)) is NOTHING
    assert settled(ImageFile.layers(exr_path)) == ("",)

    untagged_cfg = PyOpenColorIO.Config()
    untagged_cfg.setVersion(2, 0)
    for name in ("ByteSpace", "FloatSpace", "Fallback"):
        untagged_cfg.addColorSpace(PyOpenColorIO.ColorSpace(name=name))
    untagged_cfg.setRole("default_byte", "ByteSpace")
    untagged_cfg.setRole("default_float", "FloatSpace")
    rules = PyOpenColorIO.FileRules()
    rules.setDefaultRuleColorSpace("Fallback")
    untagged_cfg.setFileRules(rules)
    assert settled(read_file(png_path, untagged_cfg)).colorspace == "ByteSpace"
    assert settled(read_file(exr_path, untagged_cfg)).colorspace == "FloatSpace"

    rec2020_cfg = PyOpenColorIO.Config()
    rec2020_cfg.setVersion(2, 5)
    rec2020_disp = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="Rec.2020", interopID="blender:g24_rec2020_display")
    rec2020_cfg.addColorSpace(rec2020_disp)
    rec2020_png = tmp_path / "rec2020.png"
    rec2020 = ImageFile(pixels=numpy.full((2, 2, 3), 0.5, dtype=numpy.float32), colorspace=rec2020_disp.getName())
    settled(rec2020.written(rec2020_png, Storage(depth=Depth.UINT8), {}, rec2020_cfg))
    cicp = settled(images.opened(rec2020_png, lambda image: Ok(tuple(image.spec().getattribute("CICP")))))
    assert cicp == (9, 14, 0, 1)


def test_jpeg_generations_degrades_repeatedly_and_zero_count_is_identity() -> None:
    """Zero JPEG generations returns input unchanged; repeated low-quality cycles preserve shape and introduce loss."""
    rng = numpy.random.default_rng(12)
    rgb = rng.integers(0, 256, size=(16, 16, 3), dtype=numpy.uint8)
    numpy.testing.assert_array_equal(settled(formats.generations(rgb, quality=80, subsampling="4:4:4", count=0)), rgb)
    degraded = settled(formats.generations(rgb, quality=15, subsampling="4:2:0", count=4))
    assert degraded.shape == rgb.shape
    assert degraded.dtype == numpy.uint8
    assert not numpy.array_equal(degraded, rgb)


# --- [DOCUMENTS_AND_DNG]


def test_document_writes_layered_tiff_with_masks_groups_and_unicode_names(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """Layered TIFF round-trips composite, mask channel, nested group dividers, and Unicode layer names via psdtags."""
    h, w = 4, 6
    color = numpy.full((h, w, 3), 200, dtype=numpy.uint8)
    alpha = numpy.full((h, w), 255, dtype=numpy.uint8)
    mask = numpy.full((h, w), 128, dtype=numpy.uint8)
    composite = numpy.concatenate((color, alpha[..., None]), axis=-1)

    doc = Document(
        layers=(
            PixelLayer(name="Base", color=color, alpha=alpha),
            LayerGroup(name="グループ", layers=(PixelLayer(name="Masked_層", color=color // 2, alpha=alpha, mask=Some(mask), opacity=0.5, visible=False),)),
        ),
        composite=composite,
        colorspace="sRGB - Display",
        density=72.0 / 0.0254,
    )
    out = tmp_path / "layered.tif"
    assert settled(doc.written(out, ocio_config)) == out

    with tifffile.TiffFile(out) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        numpy.testing.assert_array_equal(page.asarray(), composite)
        source_tag = page.tags["ImageSourceData"].value
        parsed = psdtags.TiffImageSourceData.frombytes(source_tag)
        unicode_names = [next(item.value for item in layer.info if isinstance(item, psdtags.PsdString)) for layer in parsed.layers.layers]
        assert unicode_names == ["Base", "</Layer group>", "Masked_層", "グループ"]
        masked_layer = parsed.layers.layers[2]
        assert any(ch.channelid == psdtags.PsdChannelId.USER_LAYER_MASK for ch in masked_layer.channels)

    assert settled(Document.layer_names(out)) == ("Base", "Masked_層", "グループ")
    reread = settled(Document.read(out, colorspace="sRGB - Display"))
    numpy.testing.assert_array_equal(reread.composite, composite)
    assert len(reread.layers) == 2

    for dtype, fill, opaque, mask_value in ((numpy.uint16, 42000, numpy.iinfo(numpy.uint16).max, 32768), (numpy.float32, 0.75, 1.0, 0.25)):
        rgb = numpy.full((h, w, 3), fill, dtype=dtype)
        layer_alpha = numpy.full((h, w), opaque, dtype=dtype)
        expected_mask = numpy.full((h, w), mask_value, dtype=dtype)
        layer = PixelLayer(name="Layer", color=rgb, alpha=layer_alpha, mask=Some(expected_mask))
        doc_path = tmp_path / f"layered_{dtype.__name__}.tif"
        layer_composite = numpy.concatenate((rgb, layer_alpha[..., None]), axis=-1)
        settled(Document(layers=(layer,), composite=layer_composite, colorspace=doc.colorspace, density=doc.density).written(doc_path, ocio_config))
        decoded = settled(Document.read(doc_path, colorspace=doc.colorspace))
        layer0 = decoded.layers[0]
        assert isinstance(layer0, PixelLayer)
        numpy.testing.assert_allclose(layer0.color, rgb, atol=1e-6)
        (decoded_mask,) = layer0.mask.to_list()
        numpy.testing.assert_allclose(decoded_mask, expected_mask, atol=1e-6)


def test_linear_raw_writes_dng_tags_and_refuses_singular_basis(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """LinearRaw DNG writes DNGVersion, inverted ColorMatrix1, exposure, and optics tags, and refuses singular bases."""
    rec_basis = settled(basis(ocio_config, REC709_SCENE))
    frame = numpy.full((4, 6, 3), 0.18, dtype=numpy.float32)
    raw = LinearRaw(make="Rasm", model="VirtualCam", exposure=1.5, optics=Some(Optics(focal_length=0.05, f_number=2.8)))
    dng_path = tmp_path / "frame.dng"
    assert settled(raw.written(dng_path, frame, rec_basis)) == dng_path

    with tifffile.TiffFile(dng_path) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        tags = page.tags
        assert tags["Make"].value == "Rasm"
        assert tags["Model"].value == "VirtualCam"
        assert tuple(tags["DNGVersion"].value) == (1, 4, 0, 0)
        cm = numpy.array([num / den for num, den in zip(tags["ColorMatrix1"].value[0::2], tags["ColorMatrix1"].value[1::2])]).reshape(3, 3)
        numpy.testing.assert_allclose(cm, numpy.linalg.inv(rec_basis), atol=1e-5)
        exp_num, exp_den = tags["BaselineExposure"].value
        assert exp_num / exp_den == pytest.approx(1.5, abs=1e-5)
        fl_num, fl_den = tags["FocalLength"].value
        assert fl_num / fl_den == pytest.approx(50.0, abs=1e-4)

    assert len(refused(raw.written(tmp_path / "singular.dng", frame, numpy.zeros((3, 3), dtype=numpy.float64)), Reason.FAILED)) == 1


# --- [MULTILAYER_AND_CRYPTOMATTE]


@pytest.fixture(scope="module", params=(pytest.param(False, id="multipart"), pytest.param(True, id="interleaved")))
def beauty_depth_parts(request: pytest.FixtureRequest) -> tuple[tuple[Pass, ...], ...]:
    """Supplies the same immutable pass layout in separate and interleaved parts."""
    beauty = Pass(layer="Beauty", channels=("R", "G", "B"), role=PassRole.COLOR)
    depth = Pass(layer="Depth", channels=("Z",), role=PassRole.DATA)
    return ((beauty, depth),) if request.param else ((beauty,), (depth,))


def test_multilayer_forces_lossless_deflate_on_data_passes_and_supports_picked_and_rewritten(tmp_path: pathlib.Path, beauty_depth_parts: tuple[tuple[Pass, ...], ...]) -> None:
    """Lossy DWA storage upgrades any part holding PassRole.DATA to lossless Deflate FLOAT while preserving beauty."""
    beauty, depth = itertools.chain.from_iterable(beauty_depth_parts)
    beauty_pixels = numpy.full((6, 8, 3), (0.5, 0.25, 0.125), dtype=numpy.float32)
    depth_pixels = numpy.linspace(1.0, 48.0, 48, dtype=numpy.float32).reshape(6, 8, 1)
    planes = {beauty: beauty_pixels, depth: depth_pixels}

    path = tmp_path / "multi.exr"
    storage = Storage(depth=Depth.HALF, compression=Some(formats.Dwa()))
    settled(Multilayer.written(path, beauty_depth_parts, storage, (8, 6), {"volatile": "v1", "stable": "keep"}, lambda p: Ok(planes[p])))

    multi = settled(Multilayer.read(path))
    assert set(settled(ImageFile.layers(path))) == {"Beauty", "Depth"}
    assert multi.metadata(0).get("stable") == "keep"
    assert settled(multi.id_manifest(0)) is NOTHING
    expected = ("dwaa", "zip") if len(beauty_depth_parts) == 2 else ("zip",)
    with closing(OpenImageIO.ImageInput.open(str(path))) as native:
        for index, codec in enumerate(expected):
            assert native.seek_subimage(index, 0), native.geterror()
            assert native.spec().get_string_attribute("compression").startswith(codec)
        assert not native.seek_subimage(len(expected), 0)

    recovered_z = settled(multi.picked(("Missing", "Depth"), ("Z",)))
    numpy.testing.assert_array_equal(recovered_z, depth_pixels)

    assert len(refused(multi.picked(("NoA", "NoB"), ("R",)), Reason.ABSENT)) == 1

    mtime_before = path.stat().st_mtime_ns
    settled(Multilayer.rewritten(path, NOTHING, lambda names: names))
    assert path.stat().st_mtime_ns == mtime_before

    settled(Multilayer.rewritten(path, Some(OpenImageIO.ROI(1, 7, 1, 5)), lambda names: tuple(n.replace("Beauty.", "Main.") for n in names)))
    rewritten = settled(Multilayer.read(path))
    assert any(layer.name == "Main" for layer in rewritten.layers)
    assert (rewritten.parts[0].full_width, rewritten.parts[0].full_height) == (6, 4)


@pytest.mark.skipif(sys.platform != "darwin", reason="MaterialX Metal renderer")
def test_materialx_composes_signed_texture_and_unspecified_image_default_in_texture_space(tmp_path: pathlib.Path) -> None:
    """Signed channels and connected image defaults survive a multipart Metal bake."""
    size = 13, 7
    slopes = numpy.linspace(-1.2, 1.6, 2 * math.prod(size), dtype=numpy.float32).reshape(*reversed(size), 2)
    field = Pass(layer="Slope", channels=("X", "Y"), role=PassRole.DATA)
    settled(Multilayer.written(tmp_path / "cut.exr", ((field,),), Storage(), size, {}, lambda _: Ok(slopes)))
    graph = tmp_path / "cut.mtlx"
    graph.write_text(
        """<materialx version="1.39"><nodegraph name="Cut">
        <image name="relief" type="vector2"><input name="file" type="filename" value="cut.exr"/></image>
        <image name="offset" type="vector2"><input name="default" type="vector2" value="-0.7, 0.2"/></image>
        <add name="shift" type="vector2">
          <input name="in1" type="vector2" nodename="relief"/>
          <input name="in2" type="vector2" nodename="offset"/>
        </add>
        <output name="slope" type="vector2" nodename="shift"/>
        </nodegraph></materialx>""",
        encoding="utf-8",
    )
    file = settled(baked(graph, tmp_path / "result.exr", {field: "Cut/slope"}, size=size).bind(Multilayer.read))
    numpy.testing.assert_allclose(settled(file.plane(file.layers[0], field.channels)), numpy.add(slopes, (-0.7, 0.2)), atol=1e-6)


def test_rebasing_mixed_exr_keeps_exact_integer_ids_and_native_pixel_types(tmp_path: pathlib.Path) -> None:
    """Channel renames and a display-window rebase preserve UINT, HALF, and FLOAT samples exactly."""
    path = tmp_path / "overscan.exr"
    ids = numpy.array([[0, 1, 2**24 + 1, 2**32 - 1]], dtype=numpy.uint32)
    depth = numpy.nextafter(numpy.ones_like(ids, dtype=numpy.float32), numpy.float32(2))
    red = numpy.full_like(ids, 0.5, dtype=numpy.float16)
    OpenEXR.File({}, {"Object.ID": ids, "Depth.V": depth, "Beauty.R": red}).write(str(path))
    settled(Multilayer.rewritten(path, Some(OpenImageIO.ROI(1, 3, 0, 1)), lambda names: tuple(name.replace("Depth.V", "Depth.Z") for name in names)))
    with OpenEXR.File(str(path), separate_channels=True) as delivered:
        planes = delivered.channels()
        numpy.testing.assert_array_equal(planes["Object.ID"].pixels, ids, strict=True)
        numpy.testing.assert_array_equal(planes["Depth.Z"].pixels, depth, strict=True)
        numpy.testing.assert_array_equal(planes["Beauty.R"].pixels, red, strict=True)


def test_multilayer_fingerprint_filters_metadata_without_excluding_pixels(tmp_path: pathlib.Path, beauty_depth_parts: tuple[tuple[Pass, ...], ...]) -> None:
    """Excluded metadata is ignored, but included metadata and pixels affect the fingerprint."""
    beauty, depth = itertools.chain.from_iterable(beauty_depth_parts)
    storage = Storage(depth=Depth.FLOAT, compression=Some(Deflate()))
    plane = numpy.full((2, 3, 3), 0.5, dtype=numpy.float32)
    distances = numpy.ones((2, 3, 1), dtype=numpy.float32)

    def written(name: str, volatile: str, stable: str, pixels: NDArray[numpy.float32]) -> Multilayer:
        path = tmp_path / f"{name}.exr"
        planes = {beauty: pixels, depth: distances}
        settled(Multilayer.written(path, beauty_depth_parts, storage, (3, 2), {"volatile": volatile, "stable": stable}, lambda item: Ok(planes[item])))
        return settled(Multilayer.read(path))

    original = written("original", "v1", "s1", plane)
    changed_volatile = written("volatile", "v2", "s1", plane)
    changed_stable = written("stable", "v1", "s2", plane)
    changed_pixels = written("pixels", "v1", "s1", plane * 2)
    fingerprint = settled(original.fingerprint(include=lambda name: name == "stable"))

    assert fingerprint == settled(changed_volatile.fingerprint(include=lambda name: name == "stable"))
    assert fingerprint != settled(changed_stable.fingerprint(include=lambda name: name == "stable"))
    assert fingerprint != settled(changed_pixels.fingerprint(include=lambda name: name == "stable"))
    assert settled(original.fingerprint(include=lambda name: name == "volatile")) != settled(changed_volatile.fingerprint(include=lambda name: name == "volatile"))
    assert original.parts[0].get_string_attribute("volatile") == "v1"


def test_cryptomatte_clamps_exponents_partitions_views_computes_coverage_and_refuses_bad_manifests(tmp_path: pathlib.Path) -> None:
    """Cryptomatte clamps exponents to [1, 254], splits per-part views, measures areas/fills, and refuses invalid inputs."""
    clamped_zero, clamped_max = 0x00923456, 0xFF654321
    manifest = '{"floor": "00123456", "hero": "ffe54321"}'

    def rank_plane(id_bits: int, cov: float) -> NDArray[numpy.float32]:
        buf = numpy.zeros((2, 2, 4), dtype=numpy.float32)
        buf.view(numpy.uint32)[0, 0, 0] = id_bits
        buf[0, 0, 1] = cov
        return buf

    crypto_path = tmp_path / "crypto.exr"
    (out,) = option.of_optional(OpenImageIO.ImageOutput.create(str(crypto_path))).to_list()

    def spec_for(view_name: str) -> OpenImageIO.ImageSpec:
        spec = OpenImageIO.ImageSpec(2, 2, 4, OpenImageIO.FLOAT)
        spec.channelnames = ("CryptoObject00.R", "CryptoObject00.G", "CryptoObject00.B", "CryptoObject00.A")
        spec.attribute("name", f"CryptoObject00_{view_name}")
        spec.attribute("view", view_name)
        spec.attribute("cryptomatte/abc1234/name", "CryptoObject")
        spec.attribute("cryptomatte/abc1234/manifest", manifest)
        return spec

    specs = list(map(spec_for, ("left", "right")))
    assert out.open(str(crypto_path), specs)
    assert out.write_image(rank_plane(clamped_zero, 0.75))
    assert out.open(str(crypto_path), specs[1], "AppendSubimage")
    assert out.write_image(rank_plane(clamped_max, 0.5))
    assert out.close()

    multi = settled(Multilayer.read(crypto_path))
    mattes = settled(Matte.found(multi, header=multi.parts[0]))
    assert frozenset(m.view for m in mattes) == {Some("left"), Some("right")}
    assert len(mattes) == 2
    left_matte = next(m for m in mattes if m.view == Some("left"))
    assert left_matte.ids == {"floor": clamped_zero, "hero": clamped_max}

    cov = settled(left_matte.coverage(frozenset({"floor", "unknown"})))
    assert cov[0, 0] == pytest.approx(0.75)
    assert cov[1, 1] == 0.0
    areas = settled(left_matte.areas())
    assert areas == pytest.approx({"floor": 0.75 / 4, "hero": 0.0})
    filled = settled(left_matte.filled(frozenset({"floor"}), numpy.array([1.0, 0.5, 0.25])))
    numpy.testing.assert_allclose(filled[0, 0], [0.75, 0.375, 0.1875, 0.75], atol=1e-6)

    bad_header = OpenImageIO.ImageSpec(multi.parts[0])
    bad_header.attribute("cryptomatte/abc1234/manifest", '{"bad": "not8hex!"}')
    assert len(refused(Matte.found(multi, header=bad_header), Reason.UNREADABLE)) == 1

    mv_spec = OpenImageIO.ImageSpec(multi.parts[0])
    mv_spec.attribute("multiView", OpenImageIO.TypeDesc("string[2]"), ["left", "right"])
    mv_multi = Multilayer(path=crypto_path, parts={0: mv_spec})
    assert len(refused(Matte.found(mv_multi, header=multi.parts[0]), Reason.OUTSIDE)) == 1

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
