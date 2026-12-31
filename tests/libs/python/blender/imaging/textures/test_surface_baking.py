"""Materials formed, folded and compared by the native shader library of this workspace."""

import copy
import ctypes
from pathlib import Path
import shutil
import sys

import msgspec
import numpy
import pytest

from rasm.bindings.errors import NativeFailure
from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.listings import material_library
from rasm.testing.outcomes import refused, settled
from rasm.textures.materials.designs import Design, Varying
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.programs import Tile
from rasm.textures.materials.search import Appearance, Comparison

# --- [VALUES] ---------------------------------------------------------------------------

_BUILT = material_library() if sys.platform == "darwin" else None
pytestmark = [pytest.mark.skipif(_BUILT is None, reason="Metal device and a built material library"), pytest.mark.timeout(30, method="thread")]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _texture(library: MaterialLibrary, /, *, base: str = "photograph", **controls: object) -> Outcome[Design]:
    """Read a one-stage `material_texture` design over `base` and `controls`."""
    return Design.read(library, {"formed": [{"stage": "material_texture", "base": base, **controls}]})


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def built() -> Path:
    """Name the build without loading its native library."""
    assert _BUILT is not None
    return _BUILT


@pytest.fixture(scope="module")
def library(built: Path) -> MaterialLibrary:
    """Open the library built last."""
    return settled(MaterialLibrary.open(path=built))


@pytest.fixture(scope="module")
def designs(library: MaterialLibrary) -> tuple[Design, Design]:
    """Edit height before roughness, in the opposite order to the stages that hold them."""
    first = settled(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": 0.3}, {"stage": "material_displacement", "height": 0.003}]}))
    return first, settled(first.edited({"formed[1].height": 0.002, "formed[0].roughness": 0.6}))


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_listing_of_other_headers_opens_no_library(built: Path, tmp_path: Path) -> None:
    """Refuse shaders listed for another version before any call reads a wrong layout."""
    kept = shutil.copyfile(built.with_suffix(".metallib"), tmp_path / "aged.metallib")
    listing = msgspec.json.decode(built.with_suffix(".json").read_bytes(), type=dict[str, msgspec.Raw])
    interface = msgspec.json.decode(listing["interface"], type=dict[str, msgspec.Raw])
    digest = msgspec.json.decode(interface["digest"], type=str)
    aged = interface | {"digest": f"{int(digest, 16) ^ 1:0{len(digest)}x}"}
    kept.with_suffix(".json").write_bytes(msgspec.json.encode(listing | {"interface": aged}))
    refused(MaterialLibrary.open(path=built, shaders=(kept,)), Reason.INVALID, subject=str(built.with_name(f"lib{built.name}.dylib")))


def test_a_control_follows_its_picture_and_leaves_the_others_alone(library: MaterialLibrary) -> None:
    """Read each quarter of a picture at its own corner of the surface, between the control's ends."""
    quarters = numpy.array([[0.0, 1.0], [0.25, 0.75]], numpy.float32).repeat(16, axis=0).repeat(16, axis=1)[..., None]
    edge, size = "clamp", quarters.shape[0]
    roughness = Varying({"stage": "field_picture", "picture": quarters, "sides": (edge,) * 3}, ((0.0, 0.2), (1.0, 0.6)), blend="linear")
    tile = Tile(texels=size, pitch=0.001, across=edge, down=edge)
    maps = settled(_texture(library, roughness=roughness).bind(Design.program).bind(lambda program: program.raster(tile)).bind(lambda raster: raster.maps(("specular_roughness", "specular_ior"))))
    numpy.testing.assert_allclose(maps["specular_roughness"][:: size - 1, :: size - 1, 0], [[0.2, 0.6], [0.3, 0.5]], atol=1e-3)
    numpy.testing.assert_allclose(maps["specular_ior"], [[[1.5]]], atol=1e-6)


def test_a_refused_control_is_named_with_its_limits(library: MaterialLibrary) -> None:
    """Report the control outside its limits by its place before any work reaches the device."""
    (fault,) = refused(_texture(library, roughness=3.0), Reason.INVALID, cause=NativeFailure)
    assert isinstance(fault.cause, NativeFailure)
    assert (fault.member, fault.cause.least, fault.cause.most) == ("formed[0].roughness", 0.0, 1.0)


def test_an_unknown_name_is_answered_with_the_names_held(library: MaterialLibrary) -> None:
    """Report the settings a stage has where a caller asks for another."""
    (fault,) = refused(_texture(library, base="photogrph"), Reason.INVALID, cause=NativeFailure)
    assert fault.member == "formed[0].base"
    assert "photograph" in str(fault.cause)


def test_changes_name_every_place_where_two_designs_differ(designs: tuple[Design, Design]) -> None:
    """List places as the document states them, whatever order they were edited in, and those that leave their presets without another design."""
    first, second = designs
    places = ("formed[0].roughness", "formed[1].height")
    assert settled(first.changes(second)) == places
    assert settled(first.changes(first)) == ()
    assert settled(first.changes()) == places


@pytest.mark.parametrize(
    "written, reply, fault",
    [
        (1, (b"formed[0].roughness",), Fault(reason=Reason.OUTSIDE, subject="Design change count", member="2", cause=1)),
        (3, (b"formed[0].roughness", b"formed[1].height"), Fault(reason=Reason.OUTSIDE, subject="Design change count", member="2", cause=3)),
        (2, (None, b"formed[1].height"), Fault(reason=Reason.ABSENT, subject="Design change 1", member="place")),
        (2, (b"formed[0].roughness", None), Fault(reason=Reason.ABSENT, subject="Design change 2", member="place")),
    ],
    ids=["count shrank", "count grew", "missing first place", "missing second place"],
)
def test_an_incomplete_native_comparison_never_returns_a_partial_list(designs: tuple[Design, Design], written: int, reply: tuple[bytes | None, ...], fault: Fault) -> None:
    """Size for two places, then supply a different count or a missing name through the listed native signature."""
    first, second = designs
    native, name = first.library.native, "material_design_changes_read"
    interface = native.records.listing.interface
    done = interface.cases[interface.functions[name].result.type]["done"]

    def incomplete(_left: object, _right: object, places: "ctypes._Pointer[ctypes.c_char_p]", capacity: int, count: "ctypes._Pointer[ctypes.c_size_t]", _error: object, /) -> int:
        count[0] = written if capacity else 2
        for index, place in enumerate(reply[:capacity]):
            places[index] = place
        return done

    altered = copy.replace(native, functions={name: type(native.functions[name])(incomplete)})
    receiver = copy.replace(first, library=copy.replace(first.library, native=altered))
    assert refused(receiver.changes(second), fault.reason) == (fault,)


def test_designs_of_two_libraries_are_not_compared(built: Path, library: MaterialLibrary) -> None:
    """Refuse a design of another library in place of finding it equal."""
    first, second = (settled(_texture(held)) for held in (library, settled(MaterialLibrary.open(path=built))))
    refused(first.changes(second), Reason.INVALID, subject="design", cause=NativeFailure)


def test_a_fold_counts_a_coat_by_the_light_it_reflects_head_on(library: MaterialLibrary) -> None:
    """Take a coat that reflects a quarter of that light into metal under it, and leave a bare texel, or a coat with a picture of its own, as it was."""
    even = {
        "base_color": (0.4, 0.2, 0.1, 1.0),
        "conductor": (0.08, 0.06, 0.04, 1.0),
        "coat_ior": (1.5,),
        "coat_darkening": (0.0,),
        "coat_roughness": (0.0,),
        "specular_roughness": (0.5,),
        "haze": (1.0, 1.0, 1.0, 0.5),
        "haze_roughness": (0.6,),
        "slope": (0.2, -0.4),
        "coat_slope": (0.4, 0.0),
        "slope_variance": (0.04,),
    }
    planes = {name: numpy.array([[lanes]], numpy.float32) for name, lanes in even.items()} | {"coat_color": numpy.array([[[0.5, 1.0, 1.0, 0.5], [0.5, 1.0, 1.0, 0.0]]], numpy.float32)}
    bare = {name: even[name] for name in ("base_color", "conductor", "slope", "slope_variance", "specular_roughness", "haze")}
    coated = {"base_color": (0.3, 0.2, 0.1, 1.0), "conductor": (0.06, 0.06, 0.04, 1.0), "slope": (0.25, -0.3), "slope_variance": (0.03,), "specular_roughness": ((0.75 * 0.5**4) ** 0.25,)}
    joined = {"specular_roughness": ((0.5 * 0.5**4 + 0.5 * 0.6**4) ** 0.25,), "haze": (1.0, 1.0, 1.0, 0.0)}
    for taken, expected in ((1.0, ({**bare, **coated}, bare)), (0.0, ({**bare, **joined},) * 2)):
        folded = library.folded(planes, (taken, 0.0, 0.0, 0.0), bare, joined=taken == 0.0)
        for name, plane in folded.items():
            numpy.testing.assert_allclose(plane[0], [texel[name] for texel in expected], atol=1e-6, err_msg=f"{name} with {taken} of the coat taken in")


def test_two_colors_pair_with_one_by_their_shares(library: MaterialLibrary) -> None:
    """Place each pair by its rows in the two palettes, where the second holds fewer colors than a record has room for."""
    first, second = Appearance((0.6, 0.0, 0.0, 0.75, 0.3, 0.1, 0.0, 0.25)), Appearance((0.5, 0.0, 0.0, 1.0))
    numpy.testing.assert_allclose(settled(Comparison().difference(library, first, second)).pairs, ((0, 0, 0.75), (1, 0, 0.25)), atol=1e-5)


def test_a_comparison_takes_whole_rows_up_to_its_room(library: MaterialLibrary) -> None:
    """Keep 8 colors and 6 sizes of pattern, and refuse a part of a row or one row more by the numbers given."""
    whole = settled(Comparison().likeness(library, Appearance((0.5,) * 32, (0.5,) * 60))).picture
    assert (whole.color_count, whole.octave_count) == (8, 6)
    for look, count in ((Appearance((0.5,) * 5), 5), (Appearance((0.5,) * 33), 33), (Appearance((0.5,) * 4, (0.5,) * 11), 11), (Appearance((0.5,) * 4, (0.5,) * 61), 61)):
        (fault,) = refused(Comparison().likeness(library, look), Reason.OUTSIDE, subject="appearance")
        assert fault.cause == count
