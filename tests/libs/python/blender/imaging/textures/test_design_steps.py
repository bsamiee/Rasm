"""What a step of a design states, read from its text through the records of a listing."""

import msgspec
import pytest

from rasm.testing.outcomes import settled
from rasm.textures.materials.designs import Step, Varying
from rasm.textures.materials.listing import Listing, SlotKind

# --- [FIXTURES] -------------------------------------------------------------------------


def member(path: str, kind: str = "number", /, **facts: object) -> dict[str, object]:
    """States one member of a record as a listing does."""
    return {"path": path, "kind": kind, "offset": 0, "lanes": 1, **facts}


@pytest.fixture(scope="module")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """List a wall with a kiln of its own presets, a list of any length and members that hold no number."""
    wall = [member("lean", lanes=2), member("color", "color", lanes=4), member("kiln", "part", part="kiln"), member("veins", "part", part="kiln", count=2, stride=8)]
    named = [member("strands", count=3, stride=4), member("cut", "entry", part="lots", scalar="uint32"), member("mixed", "word", scalar="uint32")]
    slots = [member("lots", "rows", part="lot"), member("scan", "picture"), member("mask", "field"), member("under", "surface"), member("frame", supplied=True)]
    usual = {"name": "usual", "values": {"lean": [0.1, 0.1], "color": [1, 0, 0, 1], "kiln.heat": [1300]}}
    lots = [{"name": "red", "values": {"name": [77], "share": [2]}}, {"name": "pale", "values": {"name": [99], "share": [1]}}]
    laid = {
        "name": "laid",
        "values": {"kiln.heat": [1350], "kiln.bow": [0.003], "strands": [4, 5], "cut": [2], "mixed": [77]},
        "bases": {"kiln": "wood"},
        "rows": {"lots": lots},
        "follows": {"lean": {}},
    }
    records = [
        {"name": "wall", "size": 64, "role": "substance", "surfaces": 1, "parameters": [*wall, *named, *slots], "presets": [usual, laid]},
        {"name": "kiln", "size": 8, "parameters": [member("heat"), member("bow")], "presets": [{"name": "wood", "values": {"heat": [1200], "bow": [0.003]}}]},
        {"name": "lot", "size": 8, "parameters": [member("name", "word", scalar="uint32"), member("share")]},
    ]
    path = tmp_path_factory.mktemp("listing") / "materials.json"
    path.write_bytes(msgspec.json.encode({"records": records}))
    return settled(Listing.read([path]))


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_step_differs_only_where_its_text_leaves_the_presets_it_stands_on(listing: Listing) -> None:
    """Read an even control written as one number, a part on a preset of its own, a lane that follows a field and a list entry."""
    follows = {"field": "heat", "knots": [[1200, 0.1], [1400, 0.4]], "value": 0.0, "follows": True}
    held = {"field": "heat", "knots": [], "value": 0.003, "follows": False}
    document = {"stage": "wall", "base": "usual", "lean": 0.1, "color": [1, follows, 0, 1], "kiln": {"base": "wood", "heat": 1200, "bow": held}, "lots": [{"name": "red", "share": 2}]}
    step = Step(place="formed[0]", stage=listing.stages["wall"], document=document)
    assert step.values == {"lean": (0.1, 0.1), "color[0]": 1.0, "color[2]": 0.0, "color[3]": 1.0, "kiln.heat": 1200.0, "kiln.bow": 0.003, "lots[0].share": 2.0}
    assert step.varying["color[1]"] == Varying("heat", ((1200.0, 0.1), (1400.0, 0.4)), value=0.0)
    assert {path for path, varying in step.varying.items() if not varying.follows} == {"kiln.bow"}
    assert {path: step.standard[path] for path in ("kiln.heat", "kiln.bow", "color[1]")} == {"kiln.heat": 1200.0, "kiln.bow": 0.003, "color[1]": 0.0}
    assert step.changed == {"color[1]", "kiln.bow", "lots[0].share"}
    assert step.entries["lots[0]"].name == "red"


def test_a_preset_gives_its_lists_and_names_and_what_it_changes_of_another(listing: Listing) -> None:
    """Find no change in a stage that states what its preset gives, and one where a list entry, a name or a control that followed a field is stated anew."""
    lots = [{"name": "red", "share": 2}, {"name": "pale", "share": 1}]
    document = {"stage": "wall", "base": "laid", "kiln": {"base": "wood", "heat": 1350, "bow": 0.003}, "strands": [4, 5], "cut": "pale", "mixed": "red", "lots": lots}
    given = Step(place="formed[0]", stage=listing.stages["wall"], document=document)
    assert not given.changed
    stated = {**document, "lean": 0.0, "kiln": {"base": "wood", "heat": 1200, "bow": 0.003}, "strands": [4, 6], "cut": "red", "lots": [lots[0], {"name": "pale", "share": 3}]}
    assert Step(place="formed[0]", stage=listing.stages["wall"], document=stated).changed == {"lean", "kiln.heat", "strands[1]", "cut", "lots[1].share"}


def test_members_that_hold_no_number_stand_apart_from_the_controls(listing: Listing) -> None:
    """Offer pictures, lists, fields and surfaces as slots, and nothing the library fills by itself."""
    stage = listing.stages["wall"]
    assert {slot.path: slot.kind for slot in stage.slots} == {"lots": SlotKind.ROWS, "scan": SlotKind.PICTURE, "mask": SlotKind.FIELD, "under": SlotKind.SURFACE}
    assert [control.path for control in stage.controls] == [
        "lean",
        "color",
        "kiln.heat",
        "kiln.bow",
        "veins[0].heat",
        "veins[0].bow",
        "veins[1].heat",
        "veins[1].bow",
        *(f"strands[{index}]" for index in range(3)),
        "cut",
        "mixed",
    ]
