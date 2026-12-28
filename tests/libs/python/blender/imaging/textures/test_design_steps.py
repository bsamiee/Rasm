"""Settings of the listed stages, and what a step of a design states of them."""

from collections.abc import Mapping, Sequence

import msgspec
import numpy

from rasm.testing.outcomes import settled
from rasm.textures.materials.designs import Step
from rasm.textures.materials.listing import Control, packaged_listing

# --- [OPERATIONS] -----------------------------------------------------------------------


def restated(document: Mapping[str, object], names: Sequence[str], value: object) -> dict[str, object]:
    """Changes one member of a record inside others and copies the rest."""
    first, *inner = names
    return {**document, first: restated(msgspec.convert(document[first], dict[str, object]), inner, value) if inner else value}


# --- [TESTS] ----------------------------------------------------------------------------


def test_every_listed_setting_forms_a_record_within_its_limits() -> None:
    """Each setting of a stage or part decodes, and a change reaches the control it names and no other."""
    listing = settled(packaged_listing())
    for part in listing.parts.values():
        controls = {control.path: control for control in part.controls}
        for setting in part.settings:
            assert [path for path, lanes in setting.values.items() if any(controls[path].outside(lane) for lane in lanes if lane is not None)] == [], (part.name, setting.name)

    stage, path = listing.stages["material_pointing"], "mortar.aggregate.packing.seed"
    step = Step(place="formed[0]", stage=stage, document=restated(stage.document("lime"), path.split("."), 7))
    assert step.changed == {path}
    assert step.values == {**step.standard, path: 7}


def test_controls_keep_their_digits_under_another_print_style() -> None:
    """Read the shortest number that stands for a single, whatever a package sets for the arrays it prints."""
    with numpy.printoptions(legacy="1.13"):
        assert Control(path="share").number(0.12345678) == 0.12345678
