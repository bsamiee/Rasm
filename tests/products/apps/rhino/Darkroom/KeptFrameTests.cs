using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Darkroom.Queue;
using NodaTime;
using Rasm.Editing;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class KeptFrameTests(Studio studio) {
    [Fact]
    public async Task UndoingShotRemovalRestoresItsMomentsAndPinnedPrints() {
        QueuedRender keep = Studio.Shot("Day");
        QueuedRender remove = Studio.Shot("Dusk");
        (RhinoDoc doc, CameraView camera, Seq<KeptGeneration> kept) = await studio.PhotographAsync(keep, remove);
        StateSource<ViewList> queue = ViewList.Of(doc);

        (Seq<Guid> remaining, Seq<Guid> restored, Seq<int> moments, Seq<(Plane Frame, Point3d Target, CameraLens Lens)> survivors) = await RhinoHost.RunAsync((
            from enabled in Scopes.Changed(() => doc.UndoRecordingEnabled, value => doc.UndoRecordingEnabled = value, value: true)
            from scheduled in queue.Write(new Commit<ViewList>("Queue both", current => current.Added(keep, remove)))
            from print in Studio.Opened(doc, kept[1])
            from later in Seq(1, 0, 0).MapM(moment => KeptFrames.Keep(remove.Id, moment, print, 32))
            from removed in queue.Write(new Commit<ViewList>("Remove Dusk", current => current.Removed(remove.Id)))
            from afterRemoval in ViewList.Read(doc)
            from undone in IO.lift(doc.Undo)
            from afterUndo in ViewList.Read(doc)
            from index in KeptFrames.Index(remove.Id)
            from stands in toSeq(KeptSize.Items).MapM(size => Studio.Opened(doc, kept[1], size).Map(static pinned => (pinned.Camera.Frame, pinned.Camera.Target, pinned.Camera.Lens)))
            select (afterRemoval.Entries.Map(static entry => entry.Id), afterUndo.Entries.Map(static entry => entry.Id),
                index.Map(static image => image.Moment.To()), stands)).OnMainThread);

        Assert.Equal(Seq(keep.Id), remaining);
        Assert.Equal(Seq(keep.Id, remove.Id), restored);
        Assert.Equal(Seq(0, 1), moments);
        Assert.Equal(Seq((camera.Frame, camera.Target, camera.Lens), (camera.Frame, camera.Target, camera.Lens)), survivors);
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
    public async Task AFeatheredRepairKeepsThePriorPrintAndSplicesTheGuidesWithoutColorBlending() {
        const int Feather = 8;
        QueuedRender shot = Studio.Shot("Bay");
        (RhinoDoc doc, _, Seq<KeptGeneration> kept) = await studio.PhotographAsync(shot);
        Rectangle region = new(13, 11, 48, 36);
        PixelExtent extent = PixelExtent.Validated(region.Width, region.Height).ThrowIfFail();
        ReadOnlyMemory2D<Vector4> colors = Painted(new PixelContent.Values(), static at => new Vector4(8f + at.X / 16f, 4f + at.Y / 16f, 2f, 1f)).View;
        HashMap<PlaneRole, PixelFrame> guides = toHashMap(toSeq(RenderGuide.Items).Map(guide => (guide.Plane, Painted(new PixelContent.Values(),
            at => guide == RenderGuide.Normal ? new Vector4(at.Index / 16f, at.Index / 32f, -at.Index / 64f, 1f)
                : new Vector4(new Vector3(guide == RenderGuide.Depth ? 64f + at.Index / 64f : at.Index + 1f), 1f)))).Strict());

        (Guid added, Seq<(FrameSource Source, Option<DocumentStamp> Stamp)> before, Seq<(FrameSource Source, Option<DocumentStamp> Stamp)> earlier,
            Seq<(FrameSource Source, Option<DocumentStamp> Stamp)> later, KeptGeneration repaired,
            (Option<KeptGeneration> Current, Option<KeptGeneration> Previous) newest) = await RhinoHost.RunAsync((
            from original in Read(kept[0])
            from prior in Studio.Opened(doc, kept[0])
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from stamp in DocumentStamp.Of(doc)
            from tile in IO.lift(FrameSource.Of(Painted(FrameImaging.Light(prior.Working), at => colors.Span[at.Y, at.X]), toSeq(RenderGuide.Items).Map(guide => (guide, guides[guide.Plane])).Strict()))
            from saved in KeptFrames.Patch(kept[0], prior, tile, region, 32, Some(stamp), Feather)
            from pair in KeptFrames.Pair(shot.Id, 0)
            from reread in Read(kept[0])
            from current in Read(saved)
            select (point, original, reread, current, saved, pair)).OnMainThread);

        Assert.Equal((Some(repaired), Some(kept[0])), newest);
        Assert.All(before.Zip(earlier), row => {
            Assert.False(Assert.Single(row.Second.Stamp.ToSeq()).Objects.ContainsKey(added));
            Assert.Equal(row.First.Source.Light.View.ToArray(), row.Second.Source.Light.View.ToArray());
            Assert.Equal(row.First.Source.Planes[PlaneRole.Depth].View.ToArray(), row.Second.Source.Planes[PlaneRole.Depth].View.ToArray());
        });
        Assert.All(later, row => Assert.True(Assert.Single(row.Stamp.ToSeq()).Objects.ContainsKey(added)));
        Assert.NotEqual(before[0].Source.Light.View.ToArray(), later[0].Source.Light.View.ToArray());

        ReadOnlyMemory2D<Vector4> old = before[1].Source.Light.View;
        ReadOnlyMemory2D<Vector4> now = later[1].Source.Light.View;
        Assert.Equal((old.Width, old.Height), (now.Width, now.Height));
        int middle = region.Height / 2;
        float[] ramp = [.. Enumerable.Range(0, Feather + 1).Select(inset => {
            float prior = old.Span[region.Y + middle, region.X + inset].X;
            return (now.Span[region.Y + middle, region.X + inset].X - prior) / (colors.Span[middle, inset].X - prior);
        })];
        Assert.Equal(0f, ramp[0], 1e-5f);
        Assert.Equal(1f, ramp[Feather], 1e-5f);
        Assert.All(Enumerable.Range(1, Feather), inset => {
            Assert.True(ramp[inset] > ramp[inset - 1]);
            Assert.Equal(1f, ramp[inset] + ramp[Feather - inset], 1e-4f);
        });
        Assert.All(Enumerable.Range(1, Feather / 2 - 1), inset => Assert.True(ramp[inset] < (float)inset / Feather));
        Assert.All(Enumerable.Range(0, old.Height * old.Width), pixel => {
            (int y, int x) = int.DivRem(pixel, old.Width);
            int inset = int.Min(int.Min(x - region.Left, region.Right - 1 - x), int.Min(y - region.Top, region.Bottom - 1 - y));
            Vector4 paint = inset <= 0 ? old.Span[y, x] : colors.Span[y - region.Top, x - region.Left];
            Expect.Close(inset is <= 0 or >= Feather ? paint : Vector4.Lerp(old.Span[y, x], paint, ramp[inset]), now.Span[y, x], inset <= 0 ? 0d : 1e-5d);
            Assert.All(toSeq(RenderGuide.Items).Filter(static guide => guide != RenderGuide.Albedo), guide => Assert.Equal(
                region.Contains(x, y) ? guides[guide.Plane].View.Span[y - region.Top, x - region.Left] : before[1].Source.Planes[guide.Plane].View.Span[y, x],
                later[1].Source.Planes[guide.Plane].View.Span[y, x]));
        });

        PixelFrame Painted(PixelContent content, Func<(int X, int Y, int Index), Vector4> sample)
            => new(default, extent, extent, content, PixelSamples.Fill(region.Width, region.Height, sample));

        IO<Seq<(FrameSource Source, Option<DocumentStamp> Stamp)>> Read(KeptGeneration frame)
            => Seq(KeptSize.Picture, KeptSize.Print).MapM(size => Studio.Opened(doc, frame, size).Map(static opened => (opened.Source, opened.Stamp)));
    }
}
