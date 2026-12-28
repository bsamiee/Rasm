using System.Drawing;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CaptureTests(Fixtures fixtures) {
    [Fact]
    public async Task AFailedSecondEncodingPublishesNoPicturesAndLeavesNoStagingFiles() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FileOutput files = new(OutputFolder.Validated(folder.FullName).ThrowIfFail(), Stem.Validated("proof").ThrowIfFail());
        Atom<Seq<int>> seen = Atom(Seq<int>());
        PictureSource pictures = new PictureSource.Made([.. Seq(3, 5, 7).Map(static width => IO.lift(() => new Bitmap(width, 2)))]);
        CaptureOutput output = new CaptureOutput.Pictures(IterableNE.singleton(pictures), FileExtension.Create(".png")) {
            Encode = Some<Func<Bitmap, Option<double>, Stream, IO<Unit>>>((bitmap, _, stream) =>
                IO.lift(() => bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png))
                    >> seen.SwapIO(prior => prior.Add(bitmap.Width)).Map(static _ => unit)
                    >> IO.lift(Fault.Unless(bitmap.Width is not 5, RhinoReason.Unwritable, bitmap.Width)).Map(static _ => unit)),
        };
        await Expect.FailReasonAsync(RhinoHost.Headless(doc => Captures.Save(doc, output, new CaptureDestination.Files(files))), RhinoReason.Unwritable);
        Assert.Equal(Seq(3, 5), seen.Value);
        Assert.Empty(folder.EnumerateFileSystemInfos());
    }

    [Fact]
    public async Task ACancelledStreamEncoderClosesBothOpenedStreamsAndNeverOpensTheThird() {
        await using MemoryStream first = new();
        await using MemoryStream second = new();
        MemoryStream[] streams = [first, second];
        Atom<Seq<int>> opened = Atom(Seq<int>());
        PictureSource pictures = new PictureSource.Made(Seq(3, 5, 7).Map(static width => IO.lift(() => new Bitmap(width, 1))));
        CaptureDestination.Streams target = new(index => opened.SwapIO(prior => prior.Add(index)).Map<Stream>(_ => streams[index]));
        CaptureOutput output = new CaptureOutput.Pictures(IterableNE.singleton(pictures), FileExtension.Create(".png")) {
            Encode = Some<Func<Bitmap, Option<double>, Stream, IO<Unit>>>((bitmap, _, stream) =>
                bitmap.Width is 5 ? IO.fail<Unit>(Errors.Cancelled) : IO.lift(() => bitmap.Save(stream, System.Drawing.Imaging.ImageFormat.Png))),
        };

        Error failure = await RhinoHost.Headless(doc => Captures.Save(doc, output, target)).RequireFailureAsync();

        Assert.True(Errors.Cancelled.Is(failure));
        Assert.Equal(Seq(0, 1), opened.Value);
        Assert.All(streams, static stream => Assert.False(stream.CanWrite));
        await using MemoryStream encoded = new(first.ToArray());
        using Bitmap image = new(encoded);
        Assert.Equal(new Size(3, 1), image.Size);
        Assert.Empty(second.ToArray());
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFailedCleanCaptureRestoresTheActiveDetailAndOnlyTheOriginalSelection() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (RhinoPageView page, Guid detail, Guid selected) = await RhinoHost.RunAsync(IO.lift(() => {
            Guid point = doc.Objects.AddPoint(Point3d.Origin);
            Assert.NotEqual(Guid.Empty, doc.Objects.AddPoint(new Point3d(2, 1, 0)));
            RhinoPageView sheet = doc.Views.AddPageView("Proof", 297, 210, setActive: true);
            Assert.NotNull(sheet);
            DetailViewObject drawing = sheet.AddDetailView("Plan", new Point2d(20, 20), new Point2d(150, 120), DefinedViewportProjection.Top);
            Assert.NotNull(drawing);
            Assert.True(sheet.SetActiveDetail(drawing.Id));
            Assert.True(doc.Objects.Select(point));
            return (sheet, drawing.Id, point);
        }).OnMainThread);
        ViewportSet views = new ViewportSet.Every(ViewTypeFilter.Page, Details: true);
        IO<Unit> interrupted = IO.lift(() => {
            Assert.Equal(Guid.Empty, page.ActiveDetailId);
            Assert.Empty(doc.Objects.GetSelectedObjects(includeLights: true, includeGrips: false));
        }) >> IO.fail<Unit>(Fault.Of(RhinoReason.Declined, detail));
        await Expect.FailReasonAsync(Captures.Clean(doc, views, interrupted).OnMainThread, RhinoReason.Declined);
        await RhinoHost.RunAsync(IO.lift(() => {
            Assert.Equal(detail, page.ActiveDetailId);
            Assert.Equal(selected, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: true, includeGrips: false)).Id);
        }).OnMainThread);
    }
}
