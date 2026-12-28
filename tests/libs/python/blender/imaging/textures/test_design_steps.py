"""What a step of a design states beside its presets, read from its text through the records of a listing."""

from pathlib import Path

import msgspec
import numpy

from rasm.testing.outcomes import settled
from rasm.textures.materials.designs import Step, Varying
from rasm.textures.materials.listing import Control, Listing

# --- [OPERATIONS] -----------------------------------------------------------------------


def member(path: str, kind: str = "number", /, **facts: object) -> dict[str, object]:
    """States one member of a record as a listing does."""
    return {"path": path, "kind": kind, "offset": 0, "lanes": 1, **facts}


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_step_changes_only_what_its_text_states_otherwise_than_its_presets(tmp_path: Path) -> None:
    """Find no change in a stage that states what its preset gives, and one for each lane, part, list entry and name stated anew."""
    numbers = [member("lean", lanes=2), member("color", "color", lanes=4), member("kiln", "part", part="kiln"), member("strands", count=3, stride=4)]
    names = [member("cut", "entry", part="lots", scalar="uint32"), member("mixed", "word", scalar="uint32"), member("lots", "rows", part="lot")]
    laid = {
        "name": "laid",
        "values": {"color": [1, 0, 0, 1], "kiln.heat": [1350], "kiln.bow": [0.003], "strands": [4, 5], "cut": [2], "mixed": [77]},
        "bases": {"kiln": "wood"},
        "rows": {"lots": [{"name": "red", "values": {"name": [77], "share": [2]}}, {"name": "pale", "values": {"name": [99], "share": [1]}}]},
        "follows": {"lean": {}},
    }
    records = [
        {"name": "wall", "size": 64, "role": "substance", "surfaces": 1, "parameters": numbers + names, "presets": [laid]},
        {"name": "kiln", "size": 8, "parameters": [member("heat"), member("bow")], "presets": [{"name": "wood", "values": {"heat": [1200], "bow": [0.003]}}]},
        {"name": "lot", "size": 8, "parameters": [member("name", "word", scalar="uint32"), member("share")]},
    ]
    path = tmp_path / "materials.json"
    path.write_bytes(msgspec.json.encode({"records": records}))
    stage = settled(Listing.read([path])).stages["wall"]

    red, pale = {"name": "red", "share": 2}, {"name": "pale", "share": 1}
    given = {"stage": "wall", "base": "laid", "color": [1, 0, 0, 1], "kiln": {"base": "wood", "heat": 1350, "bow": 0.003}, "strands": [4, 5], "cut": "pale", "mixed": "red", "lots": [red, pale]}
    assert not Step(place="formed[0]", stage=stage, document=given).changed

    follows = {"field": "heat", "knots": [[1200, 0.1], [1400, 0.4]], "value": 0.0, "follows": True}
    anew = {"lean": 0.0, "color": [1, follows, 0, 1], "kiln": {"base": "wood", "heat": 1200, "bow": 0.003}, "strands": [4, 6], "cut": "red", "lots": [red, pale | {"share": 3}]}
    step = Step(place="formed[0]", stage=stage, document=given | anew)
    assert step.changed == {"lean", "color[1]", "kiln.heat", "strands[1]", "cut", "lots[1].share"}
    assert (step.values["lean"], step.varying["color[1]"]) == ((0.0, 0.0), Varying("heat", ((1200.0, 0.1), (1400.0, 0.4)), value=0.0))


def test_controls_keep_their_digits_under_another_print_style() -> None:
    """Read the shortest number that stands for a single, whatever a package sets for the arrays it prints."""
    with numpy.printoptions(legacy="1.13"):
        assert Control(path="share").number(0.12345678) == 0.12345678
