"""Native records built from plain values, with every wrong one named by its place."""

import msgspec
import pytest

from rasm.bindings.listing import Listing
from rasm.bindings.values import Records, to_builtins
from rasm.records.faults import Reason
from rasm.testing.declarations import listed
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def records() -> Records:
    """Records of a fluid and a film, the film with a preset and limits."""
    interface = listed(
        {
            "vector": "float x; float y; float z",
            "source": "uint64_t field; vector velocity; uint32_t reserved",
            "scene": "vector wind; side sides[3]; source* sources; size_t source_count; kept tracked",
            "sky": "source bodies[4]; uint32_t count",
            "medium": "uint32_t code; vector smoke | float tint; float last",
            "film": "float exposure; float grain",
        },
        {},
        {"side": ("closed", "open"), "kept": ("none", "color", "age")},
    )
    film = {
        "name": "film",
        "parameters": [{"path": "exposure", "kind": "number", "code": "{stop}", "least": -8, "most": 8}, {"path": "grain", "kind": "number", "least": 0.1, "most": 1}],
        "presets": [{"name": "plain", "values": {"grain": [0.2]}}, {"name": "pushed", "values": {"grain": [0.6], "exposure": [2]}}],
    }
    return Records(listing=msgspec.convert({"interface": interface, "records": [film]}, Listing))


# --- [TESTS] ----------------------------------------------------------------------------


def test_names_and_counts_follow_from_what_is_written(records: Records) -> None:
    """The sides of a box are named one by one, a list counts itself, and names of a set of flags join."""
    scene = settled(records.record("scene", {"wind": [1, 0, 2], "sides": ["open", "closed", "open"], "sources": [{"velocity": [0, 2, 0]}, {"field": 7}], "tracked": ["color", "age"]}))

    assert to_builtins(scene.sides) == (1, 0, 1)
    assert to_builtins(scene.wind) == (1.0, 0.0, 2.0)
    assert (scene.source_count, scene.sources[0].velocity.y, scene.sources[1].field) == (2, 2.0, 7)
    assert scene.tracked == 3


def test_a_list_of_fixed_room_counts_what_was_given_unless_told_otherwise(records: Records) -> None:
    """Two suns in room for four are two, and a count that is stated stands, as 0 has a meaning of its own in some records."""
    assert settled(records.record("sky", {"bodies": [{"field": 1}, {"field": 2}]})).count == 2
    assert settled(records.record("sky", {"bodies": [{"field": 1}], "count": 0})).count == 0


def test_members_of_a_union_share_their_storage(records: Records) -> None:
    """What stands behind a union stays in its place, whichever member is written."""
    medium = settled(records.record("medium", {"smoke": [5, 6, 7], "last": 9}))

    assert (medium.tint, medium.last) == (5.0, 9.0)


def test_a_record_starts_from_its_preset(records: Records) -> None:
    """The first preset stands where none is named, and what is written wins over either."""
    assert settled(records.record("film", {})).grain == pytest.approx(0.2)
    assert to_builtins(settled(records.record("film", {"base": "pushed", "grain": 1}))) == {"exposure": 2.0, "grain": 1.0}


def test_every_wrong_value_is_named_by_its_place(records: Records) -> None:
    """All faults come at once, with the names that fit, and nobody is offered what the header reserves."""
    faults = refused(records.record("scene", {"wnd": 1, "wind": "north", "sources": [{}, {"reserved": 1}]}), Reason.ABSENT, subject="scene")

    assert [(fault.subject, fault.member) for fault in faults] == [("scene", "wnd"), ("wind", "vector"), ("sources[1]", "reserved")]
    assert "reserved" not in str(faults[2].cause)
    assert refused(records.record("film", {"exposure": 12}, "layers[1]"), Reason.OUTSIDE, subject="layers[1].exposure")[0].cause == 12
