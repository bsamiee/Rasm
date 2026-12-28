"""Tell a preview that still shows its source from a stale one, and make each picture an editor asks for once."""

from collections.abc import Callable

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import numpy

from rasm.addons.addon import Addon
from rasm.addons.settings.preferences import PreferencesPage
from rasm.blender_host.addons import Registered
from rasm.blender_host.windows import Window
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render.dependencies import content_fingerprint
from rasm.render.previews.feeds import PictureFeed, PREVIEW_QUEUE, PreviewFeed, PreviewJob, PreviewPriority
from rasm.render.previews.fingerprints import REVISIONS
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_fingerprinted_determinism_invalidation_and_transient_or_filepath_nothing(scene: bpy.types.Scene) -> None:
    """Hash render inputs through the selected modifier and exclude uncached sources."""
    mesh = bpy.data.meshes.new("Triangle")
    mesh.from_pydata([(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 1.0, 0.0)], [], [(0, 1, 2)])
    item = bpy.data.objects.new("Triangle", mesh)
    scene.collection.objects.link(item)
    item.vertex_groups.new(name="Weights").add([0], 0.75, "REPLACE")
    bevel, subsurf, shell = item.modifiers.new("Bevel", "BEVEL"), item.modifiers.new("Subsurf", "SUBSURF"), item.modifiers.new("Shell", "SOLIDIFY")
    assert isinstance(bevel, bpy.types.BevelModifier)
    assert isinstance(subsurf, bpy.types.SubsurfModifier)
    assert isinstance(shell, bpy.types.SolidifyModifier)
    subsurf.levels, shell.thickness = 1, 0.125
    tree = bpy.data.node_groups.new("Tree", "ShaderNodeTree")
    assert tree is not None
    factor = tree.nodes.new("ShaderNodeMath").inputs[0]
    image = bpy.data.images.new("Plate", width=2, height=2, alpha=True, float_buffer=True)
    edits: dict[bpy.types.ID, Callable[[float], object]] = {
        mesh: lambda amount: setattr(mesh.vertices[0].co, "z", amount),
        item: lambda amount: setattr(bevel, "width", amount),
        tree: lambda amount: setattr(factor, "default_value", amount),
        image: lambda amount: image.pixels.foreach_set(memoryview(numpy.full(16, amount, numpy.float32))),
    }
    for subject, edit in edits.items():
        edit(0.25)
        original = settled(content_fingerprint(subject))
        assert original.is_some()
        edit(0.75)
        assert settled(content_fingerprint(subject)) != original
        edit(0.25)
        assert settled(content_fingerprint(subject)) == original

    through_subsurf, whole = settled(content_fingerprint(item, before_modifier=subsurf.name)), settled(content_fingerprint(item))
    shell.thickness = 0.375
    assert settled(content_fingerprint(item, before_modifier=subsurf.name)) == through_subsurf
    assert settled(content_fingerprint(item)) != whole
    bevel.width = 0.5
    assert settled(content_fingerprint(item, before_modifier=subsurf.name)) != through_subsurf
    bevel.width, subsurf.levels = 0.25, 2
    assert settled(content_fingerprint(item, before_modifier=subsurf.name)) != through_subsurf

    image.source = "SEQUENCE"
    assert settled(content_fingerprint(image)) == NOTHING
    script = tree.nodes.new("ShaderNodeScript")
    assert isinstance(script, bpy.types.ShaderNodeScript)
    script.mode, script.filepath = "EXTERNAL", "/shaders/cloth.osl"
    assert settled(content_fingerprint(tree)) == NOTHING


def test_hot_fingerprint_and_backlog_cancellation_during_playback(registered: Registered, window: Window, scene: bpy.types.Scene) -> None:
    """Invalidate one producer while another remains runnable during playback, and make the corrected picture alone, in the turn of the stale one."""
    wanted, made = {"tile": "draft"}, list[str]()

    def job(place: str, key: str, rank: PreviewPriority = PreviewPriority.SHOWN, *, playback: bool = False) -> PreviewJob:
        def run() -> Outcome[None]:
            made.append(key)
            return Ok(None)

        return PreviewJob(place=place, key=key, rank=rank, run=run, playback=playback)

    def feed(_addon: Addon, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        return Ok(tuple(job(place, key) for place, key in wanted.items() if key not in made))

    def comparison(_addon: Addon, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        jobs = (job("left", "left", PreviewPriority.ACTIVE), job("right", "right", PreviewPriority.ACTIVE), job("tile", "reference", playback=True), job("last", "last"))
        return Ok(tuple(held for held in jobs if held.key not in made))

    edited = PreviewFeed(feed=feed)
    addon = registered((PreferencesPage(), edited, PreviewFeed(feed=comparison)))
    revisions, queue = REVISIONS[addon], PREVIEW_QUEUE[addon]
    revision, fingerprint = revisions.revision(scene), revisions.fingerprint(scene)
    settled(revisions.advance(scene))
    assert revisions.revision(scene) > revision
    assert revisions.fingerprint(scene) != fingerprint

    settled(queue.step())
    assert made == ["left", "right"]

    wanted["tile"] = "corrected"
    edited.refresh(addon)
    with bpy.context.temp_override(window=window.native):
        assert bpy.ops.screen.animation_play() == {"FINISHED"}
        settled(queue.step())
        assert made == ["left", "right", "reference"]
        assert bpy.ops.screen.animation_play() == {"FINISHED"}
    settled(queue.step())
    assert made == ["left", "right", "reference", "corrected", "last"]


def test_a_feed_makes_each_request_once_and_shows_nothing_for_a_refused_one(registered: Registered) -> None:
    """Share one result between two places, keep it while it is on screen, and show nothing once the requests are refused."""
    asked, made = {"left": 1, "right": 1}, list[int]()

    def wanted(_addon: Addon, _context: bpy.types.Context) -> Outcome[dict[str, int]]:
        return Ok(asked.copy()) if asked else Error(Fault.of(Reason.UNMET, "The feed", member="a picture"))

    def make(_addon: Addon, _place: str, request: int) -> Outcome[int]:
        made.append(request)
        return Ok(request * 10)

    feed = PictureFeed(wanted=wanted, make=make)
    active = registered((PreferencesPage(), feed))

    def shown(right: int) -> tuple[Option[Outcome[int]], ...]:
        asked["right"] = right
        feed.refresh(active)
        settled(PREVIEW_QUEUE[active].step())
        return feed.shown(active, "left"), feed.shown(active, "right")

    assert shown(right=1) == (Some(Ok(10)), Some(Ok(10)))
    assert shown(right=2) == shown(right=2) == (Some(Ok(10)), Some(Ok(20)))
    assert made == [1, 2]

    asked.clear()
    with feed.declarations(active) as (producer,):
        assert isinstance(producer, PreviewFeed)
        refused(producer.feed(active, bpy.context), Reason.UNMET)
    assert feed.shown(active, "left") == NOTHING
