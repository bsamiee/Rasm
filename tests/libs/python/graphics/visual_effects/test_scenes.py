"""Scenes read, checked and edited on a machine without the native libraries."""

from collections.abc import Mapping
from pathlib import Path

import msgspec
import pytest

from rasm.bindings.listing import Listing
from rasm.bindings.values import Records
from rasm.records.faults import Reason
from rasm.testing.listings import listed
from rasm.testing.outcomes import refused, settled
from rasm.visual_effects.operations import Catalog
from rasm.visual_effects.scenes import Curve, Interpolation, Scene

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def records() -> Records:
    """Declarations of one drawn volume, one film and one fluid."""
    interface = listed(
        {
            "slot": "void* texture; uint32_t slot",
            "field_picture": "slot picture; float scale",
            "effect_volume": "field_picture density; float amount",
            "effect_volume_scene": "uint32_t volume_count; effect_volume* volumes",
            "photograph": "float exposure",
            "fluid_scene": "float wind[3]",
            "domain": "float size[3]",
            "request": "uint32_t width",
        }
        | dict.fromkeys(("simulation_world", "simulation_fluid", "simulation_frame"), ""),
        {
            "effect_volume_plan": "size_t(effect_volume_scene* scene, request* request)",
            "imaging_film_plan": "size_t(photograph* photograph, request* request)",
            "simulation_fluid_create": "status(simulation_world* world, domain* domain, fluid_scene* scene, simulation_fluid** fluid, void** error)",
            "simulation_fluid_edit": "status(simulation_fluid* fluid, fluid_scene* scene, void** error)",
            "simulation_fluid_field_read": "status(simulation_fluid* fluid, simulation_frame* frame, quantity quantity, field_picture* volume, void** error)",
        },
        {"status": ("done",), "quantity": ("velocity", "smoke"), "effect_volume_role": ("picture", "scene", "grid"), "imaging_film_role": ("scene", "picture")},
    )
    film = {"name": "photograph", "parameters": [{"path": "exposure", "kind": "number", "least": -8, "most": 8}]}
    return Records(listing=msgspec.convert({"interface": interface, "records": [film]}, Listing))


@pytest.fixture
def document(tmp_path: Path) -> Path:
    """A plume before a hall, whose wind turns between the first and the second second."""
    (tmp_path / "hall.exr").touch()
    plume = {"kind": "fluid", "domain": {"size": [1, 1, 1]}, "scene": {"wind": {"keyframes": [[1, [0, 0, 0]], [2, [4, 0, 0]]]}}}
    layers = [
        {"operation": "effect_volume", "record": {"volumes": [{"density": {"solver": "plume", "field": "smoke"}}]}, "inputs": {"scene": {"file": "hall.exr"}}},
        {"operation": "imaging_film", "record": {"exposure": {"keyframes": [[0, 0], [4, 2]]}}},
    ]
    path = tmp_path / "scene.json"
    path.write_bytes(msgspec.json.encode({"size": [64, 32], "rate": 2, "seconds": 2, "solvers": {"plume": plume}, "layers": layers}))
    return path


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "time, interpolation, expected", [(0, "linear", 10.0), (3, "linear", 12.5), (3, "smooth", 10 + 10 * 0.15625), (3, "constant", 10.0), (6, "constant", 20.0), (9, "linear", 20.0)]
)
def test_a_curve_holds_outside_its_keyframes_and_eases_between_them(time: float, interpolation: str, expected: float) -> None:
    """Smooth easing is 3s² - 2s³, which is 0.15625 a quarter of the way."""
    assert Curve(((2, 10), (6, 20)), Interpolation(interpolation)).at(time) == pytest.approx(expected)


def test_a_scene_is_checked_without_its_libraries(document: Path, records: Records) -> None:
    """It knows its files and the seconds of its pictures."""
    scene = settled(Scene.read(document, Catalog(records), records))

    assert scene.times == (0.0, 0.5, 1.0, 1.5)
    assert scene.files == (document.with_name("hall.exr"),)


@pytest.mark.parametrize(
    "change, reason, subject, member",
    [
        ({"layers[0].operation": "effect_volum"}, Reason.ABSENT, "layers[0]", "effect_volum"),
        ({"layers[0].record.volumes[0].density.field": "smoek"}, Reason.ABSENT, "plume", "smoek"),
        ({"layers[0].record.volumes[0].amout": 1}, Reason.ABSENT, "layers[0].volumes[0]", "amout"),
        ({"layers[1].record.exposure.keyframes[1]": [4, 20]}, Reason.OUTSIDE, "layers[1].exposure", "-8 to 8"),
        ({"layers[1].inputs": {"scene": {"layer": "film"}}}, Reason.ABSENT, "layers[1]", "film"),
        ({"layers[0].inputs.scene": 3}, Reason.OUTSIDE, "layers[0].inputs.scene", "a file, a field of a solver, a layer or a supplied picture"),
        ({"solvers.plume.scene.wnd": 1}, Reason.ABSENT, "solvers.plume.scene", "wnd"),
        ({"solvers.plume.domain": None}, Reason.UNMET, "solvers.plume", "domain"),
    ],
)
def test_a_mistake_is_named_once_by_its_place(document: Path, records: Records, change: Mapping[str, object], reason: Reason, subject: str, member: str) -> None:
    """Each fault says where it stands, however many keyframes share it."""
    scene = settled(Scene.read(document, Catalog(records), records))

    assert [fault.member for fault in refused(scene.edited(change), reason, subject=subject)] == [member]


def test_an_edit_adds_takes_away_and_leaves_the_scene_as_it_was(document: Path, records: Records) -> None:
    """A place one past the end adds a layer, and nothing takes one away."""
    scene = settled(Scene.read(document, Catalog(records), records))

    assert len(settled(scene.edited({"layers[2]": {"operation": "imaging_film"}})).layers) == 3
    assert [layer.operation for layer in settled(scene.edited({"layers[1]": None})).document.layers] == ["effect_volume"]
    assert settled(Scene.read(scene.text, Catalog(records), records, folder=document.parent)).document == scene.document
