"""Operations as the session of the native library takes them, answered by the suite in its place."""

import ctypes
from unittest.mock import create_autospec

from expression import Ok
import msgspec
import numpy
import pytest

from rasm.bindings.errors import NativeFailure
from rasm.bindings.library import NativeLibrary
from rasm.bindings.listing import Listing
from rasm.bindings.metal import Queue, Texture
from rasm.bindings.values import Records
from rasm.records.faults import Reason
from rasm.testing.listings import listed
from rasm.testing.outcomes import refused, settled
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.operations import Catalog, Operation

# --- [TYPES] ----------------------------------------------------------------------------


class Seen(msgspec.Struct, frozen=True):
    """What the session was asked for one operation: roles held and wanted as bits, and the number each role is passed on by."""

    held: int
    wanted: int
    passed: tuple[int, ...]


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def seen() -> list[Seen]:
    """Operations the session received."""
    return []


@pytest.fixture
def library(seen: list[Seen]) -> EffectLibrary:
    """Library whose session notes each operation and makes the pictures it is asked for."""
    interface = listed(
        {
            "effect_volume_scene": "float amount",
            "photograph": "float exposure",
            "scheduling_request": "uint32_t width; uint32_t height; uint64_t kept; uint64_t held; uint64_t wanted",
            "scheduling_pace": "float command; float share; float timeout",
            "graphics_resource": "void* object; uint64_t offset; uint64_t version; uint32_t passed; scheduling_format format",
            "graphics_operation": "void* planner; void* record; scheduling_request request; graphics_resource* resources; size_t resource_count; graphics_stream* stream",
            "graphics_submission": "scheduling_pace pace; uint32_t* cancelled; double* share",
            "graphics_session": "",
            "graphics_stream": "",
        },
        {
            "effect_volume_plan": "size_t(effect_volume_scene* scene, scheduling_request* request)",
            "imaging_film_plan": "size_t(photograph* photograph, scheduling_request* request)",
            "graphics_session_run": "status(graphics_session* session, graphics_operation* operations, size_t count, graphics_submission* submission, void** error)",
        },
        {"status": ("done",), "scheduling_format": ("any", "rgba16_float"), "effect_volume_role": ("picture", "light", "scene"), "imaging_film_role": ("scene", "picture")},
    )
    records = Records(listing=msgspec.convert({"interface": interface}, Listing))
    signatures = records.listing.interface.functions

    def run(_session: object, operations: ctypes._Pointer[ctypes.Structure], count: int, *_: object) -> int:
        for operation in operations[:count]:
            resources = operation.resources[: operation.resource_count]
            seen.append(Seen(operation.request.held, operation.request.wanted, tuple(resource.passed for resource in resources)))
            for role, resource in enumerate(resources):
                if operation.request.wanted >> role & 1 and not resource.passed:
                    operation.resources[role].object = resource.object or 0x1000 + role
        return 0

    def failure(operation: str, status: str, _: object) -> NativeFailure:
        return NativeFailure(operation=operation, status=status, message=status)

    planner = ctypes.CFUNCTYPE(ctypes.c_size_t)(lambda: 0)
    session = ctypes.CFUNCTYPE(ctypes.c_uint32, *map(records.types.native, signatures["graphics_session_run"].parameters))(run)
    functions = {"graphics_session_run": session, "effect_volume_plan": planner, "imaging_film_plan": planner}
    queue = create_autospec(Queue, instance=True)
    queue.texture.side_effect = lambda address: Ok(picture(address))
    native = NativeLibrary(files=(), records=records, signatures=signatures, functions=functions, failure=failure)
    return EffectLibrary(queue=queue, catalog=Catalog(records), native=native, handle=ctypes.pointer(records.types.structure("graphics_session")()))


def picture(address: int, /) -> Texture:
    """Texture at an address, as a caller or the library holds one."""
    return Texture(native=address, backing=None, shape=(32, 64, 4), copied=lambda: numpy.zeros((32, 64, 4), numpy.float16))


# --- [TESTS] ----------------------------------------------------------------------------


def test_drawing_a_film_draws_the_smoke_it_shows_in_the_same_call(library: EffectLibrary, seen: list[Seen]) -> None:
    """The smoke comes first, its picture is passed on by number, and only the film's own picture is handed back."""
    smoke = Operation(name="effect_volume", record={"amount": 1}, size=(64, 32))
    film = Operation(name="imaging_film", record={}, size=(64, 32), inputs={"scene": smoke.result()})
    (pictures,) = settled(library.draw(film))

    assert seen == [Seen(held=0b0, wanted=0b1, passed=(1,)), Seen(held=0b1, wanted=0b10, passed=(1, 0))]
    assert {role: texture.native for role, texture in pictures.items()} == {"picture": 0x1001}


def test_a_picture_both_read_on_and_handed_back_needs_a_target(library: EffectLibrary, seen: list[Seen]) -> None:
    """The library passes a picture on or hands it over, so a texture of the caller serves both."""
    smoke = Operation(name="effect_volume", record={}, size=(64, 32))
    refused(library.draw(smoke, Operation(name="imaging_film", record={}, size=(64, 32), inputs={"scene": smoke.result()})), Reason.INVALID, subject="picture of effect_volume")
    assert not seen

    target = picture(0x77)
    kept = msgspec.structs.replace(smoke, targets={"picture": target})
    first, _ = settled(library.draw(kept, Operation(name="imaging_film", record={}, size=(64, 32), inputs={"scene": kept.result()})))

    assert first["picture"] is target
    assert [each.passed for each in seen] == [(0,), (0, 0)]


def test_a_picture_an_operation_is_given_is_never_handed_back_as_its_own(library: EffectLibrary, seen: list[Seen]) -> None:
    """The texture stays the caller's, and one taken for a picture of the library would be released once too often."""
    refused(library.draw(Operation(name="effect_volume", record={}, size=(64, 32), inputs={"scene": picture(0x77)}, outputs=("scene",))), Reason.OUTSIDE, subject="effect_volume")
    assert not seen
