"""Calls into a library a compiler built, from a listing of its declarations."""

import ctypes
import gc
from pathlib import Path
import subprocess

import msgspec
import pytest

from rasm.bindings.errors import NativeFailure, NativeReason
from rasm.bindings.library import NativeLibrary
from rasm.bindings.listing import Listing
from rasm.bindings.values import Records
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

static uint32_t living;
static const char refusal[] = "too thick";

static test_world* world_of(double share) {
    test_world* made = malloc(sizeof(test_world));
    made->share = share;
    ++living;
    return made;
}

uint32_t test_interface_verify(uint64_t digest) { return digest == 0xffffffffffffff01u ? 0 : 1; }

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
"""

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def library(built: Path) -> NativeLibrary:
    """The library opened with the listing it was built from."""
    return settled(NativeLibrary.load(built, records("ffffffffffffff01"), failure))


@pytest.fixture(scope="module")
def built(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """Library of the source above, built by the compiler of this machine."""
    folder = tmp_path_factory.mktemp("library")
    source = folder / "test.c"
    source.write_text(SOURCE, encoding="utf-8")
    subprocess.run(("clang", "-std=c23", "-shared", "-fPIC", "-o", folder / "libtest.so", source), check=True)
    return folder / "libtest.so"


def records(digest: str) -> Records:
    """Records of a listing for a digest."""
    interface = listed(
        {"medium": "uint32_t code; float smoke[3] | double tint", "settings": "medium* layers; size_t layer_count", "test_world": ""},
        {
            "test_interface_verify": "status(uint64_t digest)",
            "test_world_create": "status(settings* given, test_world** made, void** error)",
            "test_world_share_read": "double(test_world* held)",
            "test_world_again": "test_world*(test_world* held)",
            "test_world_destroy": "void(test_world* held)",
            "test_living_read": "uint32_t()",
        },
        {"status": ("done", "unsupported")},
        digest=digest,
    )
    return Records(listing=msgspec.convert({"interface": interface}, Listing))


def failure(operation: str, status: str, error: object) -> NativeFailure:
    """Reads the text the library left."""
    address = error.value if isinstance(error, ctypes.c_void_p) else None
    return NativeFailure(operation=operation, status=status, message="" if address is None else ctypes.string_at(address).decode())


# --- [TESTS] ----------------------------------------------------------------------------


def test_values_reach_the_layout_of_the_compiler_and_handles_end_with_their_last_holder(library: NativeLibrary) -> None:
    """Records with a union arrive as C lays them out, and each object is released the moment nothing holds it."""
    settings = settled(library.records.record("settings", {"layers": [{"code": 1, "tint": 0.25}, {"code": 0, "smoke": [9, 9, 0.5]}]}))
    gc.disable()
    try:
        world = settled(library.create("test_world_create", "world", settings))
        again = library.take("test_world_again", world)
        assert again is not None
        assert library.functions["test_world_share_read"](again) == 0.75
        assert library.functions["test_living_read"]() == 2
        del world, again
        assert library.functions["test_living_read"]() == 0
    finally:
        gc.enable()


def test_a_refusal_holds_what_the_library_said(library: NativeLibrary) -> None:
    """A status becomes the reason of its name, with the message as its cause."""
    settings = settled(library.records.record("settings", {"layers": [{"code": 1, "tint": 3}]}))
    (fault, *_) = refused(library.create("test_world_create", "world", settings), NativeReason.UNSUPPORTED, subject="world", cause=NativeFailure)
    assert str(fault.cause) == "too thick"


def test_a_listing_of_other_headers_opens_nothing(built: Path) -> None:
    """A library built from other declarations is refused before any call reads a wrong layout."""
    refused(NativeLibrary.load(built, records("1"), failure), Reason.INVALID, subject=str(built))
    refused(NativeLibrary.load(built.with_name("absent.so"), records("1"), failure), Reason.ABSENT)
