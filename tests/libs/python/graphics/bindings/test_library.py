"""Calls into a library a compiler built, from a listing of its declarations."""

from collections.abc import Mapping
from contextlib import nullcontext
import ctypes
import gc
from pathlib import Path
import subprocess
from unittest.mock import create_autospec

import msgspec
import numpy
import pytest

from rasm.bindings.errors import NativeFailure, NativeReason
from rasm.bindings.library import NativeLibrary
from rasm.bindings.metal import Queue
from rasm.bindings.values import to_builtins
from rasm.records.faults import Reason
from rasm.testing.listings import listed
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

SOURCE = """
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct medium { uint32_t code; union { float smoke[3]; double tint; }; } medium;
typedef struct settings { const medium* layers; size_t layer_count; } settings;
typedef struct test_world { double share; } test_world;
typedef struct shaders { const char* path; } shaders;
typedef struct memory { uint64_t (*room)(void*, uint64_t); void* context; } memory;
typedef struct opening { const char* archives; const char* shipped; uint64_t kept; memory memory; } opening;
typedef struct test_library { uint64_t queue; uint64_t room; uint64_t kept; uint64_t shaders; uint64_t compiled; } test_library;

static uint32_t living;
static const char refusal[] = "too thick";

static test_world* world_of(double share) {
    test_world* made = malloc(sizeof(test_world));
    made->share = share;
    ++living;
    return made;
}

uint32_t test_interface_verify(uint64_t digest) { return digest == 0xffffffffffffff01u ? 0 : 1; }

uint32_t test_library_open(void* queue, const shaders* given, size_t count, const opening* asked, test_library** library, void** error) {
    *library = malloc(sizeof(test_library));
    **library = (test_library){(uintptr_t)queue, asked->memory.room(asked->memory.context, 1), asked->kept, count, asked->shipped != 0};
    return 0;
}

const test_library* test_library_read(const test_library* held) { return held; }

void test_library_destroy(test_library* held) { free(held); }

uint32_t test_world_create(const settings* given, test_world** made, void** error) {
    double sum = 0;
    for (size_t index = 0; index < given->layer_count; ++index) {
        sum += given->layers[index].code == 1 ? given->layers[index].tint : given->layers[index].smoke[2];
    }
    *(sum > 1 ? error : (void**)made) = sum > 1 ? (void*)refusal : world_of(sum);
    return sum > 1;
}

double test_world_share_read(const test_world* held) { return held->share; }

test_world* test_world_again(const test_world* held) { return world_of(held->share); }

void test_world_destroy(test_world* held) {
    --living;
    free(held);
}

uint32_t test_living_read(void) { return living; }

typedef struct pair { float x; float y; } pair;

uint32_t test_pairs_move(const pair* pairs, size_t count, pair by, pair* moved) {
    for (size_t index = 0; index < count && count < 3; ++index) {
        moved[index] = (pair){pairs[index].x + by.x, pairs[index].y + by.y};
    }
    return count > 2;
}

const char* status_describe(uint32_t status) { return status == 1 ? "too many pairs" : "done"; }
"""

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def library(built: Path, queue: Queue) -> NativeLibrary[Queue]:
    """The library opened with the listing it was built from."""
    return settled(NativeLibrary[Queue].open(built, queue, kept=5))


@pytest.fixture
def queue() -> Queue:
    """Queue at an address of its own, which leaves 3 bytes to the libraries on it and reads their errors as text."""

    def failure(error: object, /) -> Mapping[str, object]:
        assert isinstance(error, ctypes.c_void_p)
        return {"message": ctypes.string_at(error.value or 0).decode()}

    shared: Queue = create_autospec(Queue, instance=True, native=7, room=ctypes.CFUNCTYPE(ctypes.c_uint64, ctypes.c_void_p, ctypes.c_uint64)(lambda _, __: 3), pool=nullcontext, failure=failure)
    return shared


@pytest.fixture(scope="module")
def built(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """Library of the source above, built by the compiler of this machine, with its listing and shaders beside it."""
    path = tmp_path_factory.mktemp("library") / "test"
    path.with_suffix(".c").write_text(SOURCE, encoding="utf-8")
    subprocess.run(("clang", "-std=c23", "-shared", "-fPIC", "-o", path.with_name("libtest.so"), path.with_suffix(".c")), check=True)
    for suffix in (".metallib", ".mtl4archive"):
        path.with_suffix(suffix).touch()
    path.with_suffix(".json").write_bytes(listing("ffffffffffffff01"))
    return path


def listing(digest: str) -> bytes:
    """Listing of the source above for a digest."""
    interface = listed(
        {
            "medium": "uint32_t code; float smoke[3] | double tint",
            "settings": "medium* layers; size_t layer_count",
            "shaders": "char* path",
            "memory": "void* room; void* context",
            "opening": "char* archives; char* shipped; uint64_t kept; memory memory",
            "test_library": "uint64_t queue; uint64_t room; uint64_t kept; uint64_t shaders; uint64_t compiled",
            "test_world": "",
            "pair": "float x; float y",
        },
        {
            "test_interface_verify": "status(uint64_t digest)",
            "test_library_open": "status(void* queue, shaders* shaders, size_t count, opening* opening, test_library** library, void** error)",
            "test_library_read": "test_library*(test_library* held)",
            "test_library_destroy": "void(test_library* held)",
            "test_world_create": "status(settings* given, test_world** made, void** error)",
            "test_world_share_read": "double(test_world* held)",
            "test_world_again": "test_world*(test_world* held)",
            "test_world_destroy": "void(test_world* held)",
            "test_living_read": "uint32_t()",
            "test_pairs_move": "status(pair* pairs, size_t count, pair by, pair* moved)",
            "status_describe": "char*(status status)",
        },
        {"status": ("done", "unsupported")},
        digest=digest,
    )
    return msgspec.json.encode({"interface": interface})


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_library_opens_by_its_name_on_the_queue_and_in_the_memory_it_shares(library: NativeLibrary[Queue]) -> None:
    """Its shaders and compiled pipelines are those beside it, and it asks the queue for room and keeps what the caller said."""
    assert to_builtins(library.read("test_library_read", library.handle)) == {"queue": 7, "room": 3, "kept": 5, "shaders": 1, "compiled": 1}


def test_values_reach_the_layout_of_the_compiler_and_handles_end_with_their_last_holder(library: NativeLibrary[Queue]) -> None:
    """Records with a union arrive as C lays them out, and each object is released the moment nothing holds it."""
    gc.disable()
    try:
        world = settled(library.create("test_world_create", "world", given={"layers": [{"code": 1, "tint": 0.25}, {"code": 0, "smoke": [9, 9, 0.5]}]}))
        again = library.take("test_world_again", world)
        assert again is not None
        assert library.functions["test_world_share_read"](again) == 0.75
        assert library.functions["test_living_read"]() == 2
        del world, again
        assert library.functions["test_living_read"]() == 0
    finally:
        gc.enable()


def test_a_refusal_holds_what_the_library_said(library: NativeLibrary[Queue]) -> None:
    """A status becomes the reason of its name, with the message as its cause."""
    (fault, *_) = refused(library.create("test_world_create", "world", given={"layers": [{"code": 1, "tint": 3}]}), NativeReason.UNSUPPORTED, subject="world", cause=NativeFailure)
    assert str(fault.cause) == "too thick"


def test_arrays_are_read_and_filled_where_they_lie_and_a_status_alone_says_what_failed(library: NativeLibrary[Queue]) -> None:
    """A function without an error answers through its status, and an array with gaps is refused before the library reads past it."""
    pairs, moved = numpy.array([[1, 2], [3, 4], [5, 6]], numpy.float32), numpy.zeros((3, 2), numpy.float32)
    settled(library.call("test_pairs_move", "pairs", pairs=pairs, count=2, by=(10, 20), moved=moved))
    numpy.testing.assert_array_equal(moved, [[11, 22], [13, 24], [0, 0]])

    (fault, *_) = refused(library.call("test_pairs_move", "move", pairs=pairs, count=3, by=(0, 0), moved=moved), NativeReason.UNSUPPORTED, subject="move", cause=NativeFailure)
    assert str(fault.cause) == "too many pairs"
    refused(library.call("test_pairs_move", "move", pairs=pairs[::2], count=2, by=(0, 0), moved=moved), Reason.OUTSIDE, subject="pairs")


def test_a_listing_of_other_headers_opens_nothing(built: Path, queue: Queue, tmp_path: Path) -> None:
    """A library built from other declarations is refused before any call reads a wrong layout, and a machine without the library is told so."""
    path = tmp_path / "test"
    path.with_suffix(".json").write_bytes(listing("1"))
    path.with_suffix(".metallib").touch()
    refused(NativeLibrary[Queue].open(path, queue), Reason.ABSENT, subject=str(tmp_path))
    path.with_name("libtest.so").symlink_to(built.with_name("libtest.so"))
    refused(NativeLibrary[Queue].open(path, queue), Reason.INVALID, subject=str(path.with_name("libtest.so")))
