using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Darkroom.Queue;
using NodaTime;
using Rasm.Editing;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

file sealed record SecondFrame : IEffect<SecondFrame> {
    public static SecondFrame Default { get; } = new();

    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.At(NodaTime.Duration.FromSeconds(1d / 24d)).Map(static held => Some<EffectResult>(held.Input));
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class KeptFrameTests(Studio studio, Fixtures fixtures) {
    [Fact]
    public async Task UndoingShotRemovalRestoresItsMomentsAndPinnedPrints() {
        QueuedRender keep = Studio.Shot("Day");
        QueuedRender remove = Studio.Shot("Dusk");
        (RhinoDoc doc, CameraView camera, Seq<KeptGeneration> kept) = await studio.PhotographAsync(keep, remove);
        StateSource<ViewList> queue = ViewList.Of(doc);

        (Seq<Guid> remaining, Seq<Guid> restored, Seq<int> moments, CameraPose pinned) = await RhinoHost.RunAsync((
            from enabled in Scopes.Changed(() => doc.UndoRecordingEnabled, value => doc.UndoRecordingEnabled = value, value: true)
            from scheduled in queue.Write(new Commit<ViewList>("Queue both", current => current.Added(keep, remove)))
            from print in Studio.Opened(doc, kept[1])
            from later in Seq(1, 0, 0).MapM(moment => KeptFrames.Keep(remove.Id, moment, print, 32))
            from removed in queue.Write(new Commit<ViewList>("Remove Dusk", current => current.Removed(remove.Id)))
            from afterRemoval in ViewList.Read(doc)
            from undone in IO.lift(doc.Undo)
            from afterUndo in ViewList.Read(doc)
            from index in KeptFrames.Index(remove.Id)
            from reopened in Studio.Opened(doc, kept[1])
            select (afterRemoval.Entries.Map(static entry => entry.Id), afterUndo.Entries.Map(static entry => entry.Id),
                index.Map(static image => image.Moment.To()), reopened.Camera.Pose)).OnMainThread);

        Assert.Equal(Seq(keep.Id), remaining);
        Assert.Equal(Seq(keep.Id, remove.Id), restored);
        Assert.Equal(Seq(0, 1), moments);
        Assert.Equal(camera.Pose, pinned);
    }

    [Fact]
    public async Task APictureAPersonChoosesTakesThePlaceOfTheRunsOwnAndTheRunRemembersWhatItDelivered() {
        QueuedRender shot = Studio.Shot("Loggia");
        (RhinoDoc doc, _, Seq<KeptGeneration> kept) = await studio.PhotographAsync(shot);
        ViewJob job = Assert.Single(Studio.Run((shot, new JobState.Finished(Instant.FromUnixTimeSeconds(60)), 1)).Jobs);

        (KeptGeneration rendered, KeptGeneration restored, Option<KeptGeneration> newest, HashMap<int, KeptGeneration> chosen) = await RhinoHost.RunAsync((
            from print in Studio.Opened(doc, kept[0])
            from again in KeptFrames.Save(shot.Id, SequenceNumber.MinValue, print, 32)
            from back in KeptFrames.Restore(kept[0])
            from last in KeptFrames.At(shot.Id, 0)
            from noted in KeptFrames.Choose(job.Job.Id, back)
            from read in KeptFrames.Chosen(job.Job.Id, shot.Id)
            select (again, back, last, read)).OnMainThread);
        RunReading run = new(Some(new ViewRun(job.Work.Run, [job with { Frames = [(0, rendered)] }])), new RenderFindings([]), []);

        Assert.Equal((Some(restored), kept[0].Written), (newest, restored.Written));
        Assert.Equal(Some(rendered), run.Generation(shot.Id, 0));
        Assert.Equal(Some(restored), (run with { Chosen = [(shot.Id, chosen)] }).Generation(shot.Id, 0));
    }

    [Fact]
    public async Task TheViewerAndTheFileReadOneShotAndASecondRunGoesOnFromTheFirst() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender entry = Assert.Single(await fixtures.TakeAsync(Studio.Prints(Studio.Film("Turn"))));
        EffectChain chain = EffectChain.Validated([EffectKind.Of<SecondFrame>("second-frame", EffectStage.SceneLight, EffectFamily.Film).First]).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(48, 32).ThrowIfFail();
        IO<KeptGeneration> Rendered(CameraView camera, int moment, float level)
            => from source in IO.lift(FrameSource.Of(new PixelFrame(default, extent, extent, FrameImaging.Light(Gamut.StandardRgb),
                   PixelSamples.Fill(extent.Width, extent.Height, new Vector4(new Vector3(level), 1f)))))
               from number in IO.lift(SequenceNumber.From(moment))
               from kept in KeptFrames.Capture(new RenderedView(source, doc, camera) { Time = Some(NodaTime.Duration.FromSeconds(moment / 24d)) }, entry.Id, number, 16, EffectChain.Empty)
               select kept;
        IO<float> Viewed(KeptGeneration kept)
            => (from frame in Studio.Opened(doc, kept)
                from shown in new StackRun(Some(doc), chain).Rendered(frame)
                select shown[0].X).Bracket();
        IO<float> Filed(KeptGeneration kept)
            => KeptFrames.Reading(doc, kept, KeptSize.Print, print =>
                from drawn in new StackRun(Some(doc), chain).Streams(print, static graph => Fin.Succ((Seq((graph.Root, graph.Context.Encoding)), unit)))
                from pixels in drawn.Pictures[0].Read(drawn.Pictures[0].Window)
                select pixels[0].X);

        float[] levels = await RhinoHost.RunAsync((
            from queued in ViewList.Of(doc).Write(new Commit<ViewList>("Queue the shot", current => current.Added(entry)))
            from camera in new CameraSource.Port(new ViewportTarget.Active()).Read(doc)
            from first in Seq((0, 0.125f), (1, 0.25f), (2, 0.375f)).MapM(row => Rendered(camera, row.Item1, row.Item2))
            from viewed in Viewed(first[2])
            from filed in Filed(first[2])
            from again in Rendered(camera, 1, 0.5f)
            from last in Rendered(camera, 3, 0.75f)
            from viewedLast in Viewed(last)
            from filedLast in Filed(last)
            from replaced in Viewed(first[1])
            select new[] { viewed, filed, viewedLast, filedLast, replaced }).OnMainThread);

        Assert.Equal([0.25f, 0.25f, 0.5f, 0.5f, 0.25f], levels);
    }

    [Fact]
    public async Task ARepairBlendsItsLightIntoThePrintCutsItsGuidesAtTheEdgeAndLeavesTheEarlierPrint() {
        const int Feather = 8;
        QueuedRender shot = Studio.Shot("Bay");
        (RhinoDoc doc, _, Seq<KeptGeneration> kept) = await studio.PhotographAsync(shot);
        Rectangle region = new(13, 11, 48, 36);
        PixelExtent extent = PixelExtent.Validated(region.Width, region.Height).ThrowIfFail();
        PixelFrame Painted(PixelContent content, float level) => new(default, extent, extent, content, PixelSamples.Fill(region.Width, region.Height,
            at => new Vector4(level + at.X / 16f, level + at.Y / 16f, level, 1f)));

        (Guid added, (FrameSource Source, Option<DocumentStamp> Stamp) before, (FrameSource Source, Option<DocumentStamp> Stamp) after, FrameSource patch,
            KeptGeneration repaired, (Option<KeptGeneration> Current, Option<KeptGeneration> Previous) newest) = await RhinoHost.RunAsync((
            from prior in Studio.Opened(doc, kept[0])
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from stamp in DocumentStamp.Of(doc)
            from tile in IO.lift(FrameSource.Of(Painted(FrameImaging.Light(prior.Working), 4f),
                toSeq(RenderGuide.Items).Map((guide, index) => (guide, Painted(new PixelContent.Values(), 32f + index))).Strict()))
            from saved in KeptFrames.Patch(kept[0], prior, tile, region, 32, Some(stamp), Feather)
            from current in Studio.Opened(doc, saved)
            from pair in KeptFrames.Pair(shot.Id, 0)
            select (point, (prior.Source, prior.Stamp), (current.Source, current.Stamp), tile, saved, pair)).OnMainThread);
        ReadOnlyMemory2D<Vector4> old = before.Source.Light.View;
        ReadOnlyMemory2D<Vector4> now = after.Source.Light.View;
        float[] ramp = [.. Enumerable.Range(0, Feather + 1).Select(inset => {
            float prior = old.Span[region.Y + region.Height / 2, region.X + inset].X;
            return (now.Span[region.Y + region.Height / 2, region.X + inset].X - prior) / (patch.Light.View.Span[region.Height / 2, inset].X - prior);
        })];

        Assert.Equal((Some(repaired), Some(kept[0])), newest);
        Assert.False(Assert.Single(before.Stamp.ToSeq()).Objects.ContainsKey(added));
        Assert.True(Assert.Single(after.Stamp.ToSeq()).Objects.ContainsKey(added));
        Assert.Equal(0f, ramp[0]);
        Assert.Equal(1f, ramp[Feather], 1e-5f);
        Assert.All(Enumerable.Range(1, Feather), inset => Assert.True(ramp[inset] > ramp[inset - 1]));
        Assert.All(Enumerable.Range(0, old.Height * old.Width), index => {
            (int y, int x) = int.DivRem(index, old.Width);
            int inset = int.Min(int.Min(x - region.Left, region.Right - 1 - x), int.Min(y - region.Top, region.Bottom - 1 - y));
            Vector4 paint = inset < 0 ? old.Span[y, x] : patch.Light.View.Span[y - region.Y, x - region.X];
            Expect.Close(inset < 0 ? paint : Vector4.Lerp(old.Span[y, x], paint, ramp[int.Min(inset, Feather)]), now.Span[y, x], inset < 0 ? 0d : 1e-5d);
            Assert.All(toSeq(RenderGuide.Items).Filter(static guide => guide != RenderGuide.Albedo), guide => Assert.Equal(
                inset < 0 ? before.Source.Planes[guide.Plane].View.Span[y, x] : patch.Planes[guide.Plane].View.Span[y - region.Y, x - region.X],
                after.Source.Planes[guide.Plane].View.Span[y, x]));
        });
    }
}
