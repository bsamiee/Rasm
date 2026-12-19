"""RNA snapshots of `rasm.blender.data` over animated objects and a nested settings collection: capture, the projection of a wanted state over the present one under locked members, and its restore."""

from dataclasses import dataclass
from functools import partial
from typing import Annotated

import bpy
from expression import Option, Some
from expression.collections import seq
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.rna.descriptors import Descriptor
from rasm.blender.data.rna.paths import PropertyRows
from rasm.blender.data.rna.snapshots import assigned, Snapshot
from rasm.blender.settings.attachments import Attachment
from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.plugin import Registered
from rasm.blender_host.telemetry import datablock_counts
from rasm.records.stores import content_hash
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------


# --- [CONSTANTS] ------------------------------------------------------------------------

_LOCKED = frozenset({("rotation_euler",), ("scale",)})

# --- [MODELS] ---------------------------------------------------------------------------


class _Row(bpy.types.PropertyGroup):
    """One nested RNA row."""

    label: Annotated[str, bpy.props.StringProperty(default="")]
    weight: Annotated[float, bpy.props.FloatProperty(default=1.0)]


class _Settings(bpy.types.PropertyGroup):
    """Scene settings holding a nested RNA collection."""

    gain: Annotated[float, bpy.props.FloatProperty(default=1.0)]
    active_layer: Annotated[str, bpy.props.StringProperty(default="Beauty")]
    rows: Annotated[PropertyRows[_Row], bpy.props.CollectionProperty(type=_Row)]


@dataclass(frozen=True, slots=True, kw_only=True)
class _Owners:
    """Settings record and animated objects one snapshot pass covers, under the identity declaring the record."""

    active: Identity
    settings: _Settings
    objects: tuple[bpy.types.Object, ...]
    selection: Option[tuple[Descriptor, ...]]

    def captured(self) -> tuple[Snapshot, ...]:
        """Captures the settings record and the transform of every object."""
        return (settled(Snapshot.capture(self.settings, owned=self.active.owns)), *(settled(Snapshot.capture(obj, self.selection)) for obj in self.objects))

    def changed(self) -> None:
        """Moves every object and empties the settings rows, the state each projection and restore starts from."""
        self.settings.gain = 9.0
        self.settings.rows.clear()

        def move(pair: tuple[int, bpy.types.Object], /) -> None:
            index, obj = pair
            settled(assigned(obj, {("location",): (float(index), 0.5, 10.0)}))

        seq.iter(move)(enumerate(self.objects))

    def projected(self, wanted: tuple[Snapshot, ...], present: tuple[Snapshot, ...], /) -> tuple[Snapshot, ...]:
        """Projects each wanted snapshot over its owner's present one, rotations and scales locked."""
        return tuple(settled(target.projected(owner, current, _LOCKED))[0] for owner, target, current in zip((self.settings, *self.objects), wanted, present, strict=True))

    def restored(self, snapshots: tuple[Snapshot, ...], /) -> None:
        """Writes each snapshot to its owner."""

        def restore(pair: tuple[_Settings | bpy.types.Object, Snapshot], /) -> None:
            owner, snapshot = pair
            settled(snapshot.apply(owner).outcome)

        seq.iter(restore)(zip((self.settings, *self.objects), snapshots, strict=True))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _texts(snapshots: tuple[Snapshot, ...], /) -> tuple[str, ...]:
    """Returns each snapshot's JSON text."""
    return tuple(snapshot.text for snapshot in snapshots)


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=[pytest.param((50, 8), id="objects=50-rows=8"), pytest.param((2000, 128), id="objects=2000-rows=128")])
def owners(request: pytest.FixtureRequest, registered: Registered, scene: bpy.types.Scene) -> _Owners:
    """Registers a settings record on the scene holding the case's rows and builds its objects, each keyframed at frames 1 and 24."""
    objects, rows = request.param
    attachment = Attachment(key="bench_rna", form=_Settings, owner=bpy.types.Scene)
    active = registered((attachment,))
    settings = settled(attachment.read(active, scene))
    settled(assigned(settings, {("gain",): 2.5, ("active_layer",): "Combined"}))

    def add_row(index: int, /) -> None:
        settled(assigned(settings.rows.add(), {("label",): f"row-{index:04d}", ("weight",): index * 0.25}))

    seq.iter(add_row)(range(rows))

    def animated(obj: bpy.types.Object) -> bpy.types.Object:
        assert obj.keyframe_insert(data_path="location", frame=1)
        obj.location.z += 1.0
        assert obj.keyframe_insert(data_path="location", frame=24)
        obj.location.z -= 1.0
        return obj

    built = tuple(map(animated, build_instanced_field(scene, object_count=objects, mesh_cuts=1)))
    selection = Some(tuple(settled(Descriptor.resolve(built[0], (member,), bpy.types.Property)) for member in ("location", "rotation_euler", "scale")))
    return _Owners(active=active, settings=settings, objects=built, selection=selection)


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_snapshot_capture(benchmark: BenchmarkFixture, owners: _Owners) -> None:
    """Measures capture of the settings record and every object, each snapshot's text parsing back to itself."""
    before = datablock_counts()

    snapshots = benchmark(owners.captured)
    assert tuple(settled(Snapshot.parsed("rna", text)) for text in _texts(snapshots)) == snapshots
    assert datablock_counts() == before
    benchmark.extra_info |= {"digest": content_hash(Snapshot, _texts(snapshots)).hex(), **counted(owners.captured, calls=8)}


def test_snapshot_projected(benchmark: BenchmarkFixture, owners: _Owners) -> None:
    """Measures the projection of each wanted snapshot over its owner's changed state, the projections restoring the wanted state outside the rounds."""
    wanted = owners.captured()
    owners.changed()
    project = partial(owners.projected, wanted, owners.captured())
    before = datablock_counts()

    sparse = benchmark(project)
    owners.restored(sparse)
    assert _texts(owners.captured()) == _texts(wanted)
    assert datablock_counts() == before
    benchmark.extra_info |= {"digest": content_hash(Snapshot, _texts(sparse)).hex(), **counted(project, calls=8)}


def test_snapshot_apply(benchmark: BenchmarkFixture, scene: bpy.types.Scene, owners: _Owners) -> None:
    """Measures the restore of every owner from its projection, the change made again in setup, each object's animation kept."""
    wanted = owners.captured()
    geometry, rest = digest_scene_geometry(scene), tuple(obj.location.z for obj in owners.objects)
    owners.changed()
    sparse = owners.projected(wanted, owners.captured())
    before = datablock_counts()

    benchmark.pedantic(owners.restored, args=(sparse,), setup=owners.changed, rounds=30, warmup_rounds=1)
    assert _texts(owners.captured()) == _texts(wanted)
    assert digest_scene_geometry(scene) == geometry
    scene.frame_set(24)
    assert tuple(obj.location.z for obj in owners.objects) == pytest.approx(tuple(z + 1.0 for z in rest))
    scene.frame_set(1)
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = geometry
