using System.Drawing;
using System.Drawing.Imaging;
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
    private static CaptureOutput Pictures(Func<Bitmap, Stream, IO<Unit>> encode)
        => new CaptureOutput.Pictures(IterableNE.singleton<PictureSource>(new PictureSource.Made(Seq(3, 5, 7).Map(static width => IO.lift(() => new Bitmap(width, 1))))),
            FileExtension.Create(".png")) {
            Encode = Some<Func<Bitmap, Option<double>, Stream, IO<Unit>>>((bitmap, _, stream) => encode(bitmap, stream)),
        };

    [Fact]
    public async Task AFailedSecondEncodingPublishesNoPicturesAndLeavesNoStagingFiles() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FileOutput files = new(OutputFolder.Validated(folder.FullName).ThrowIfFail(), Stem.Validated("proof").ThrowIfFail());
        Atom<Seq<int>> seen = Atom(Seq<int>());
        CaptureOutput output = Pictures((bitmap, stream) =>
            IO.lift(() => bitmap.Save(stream, ImageFormat.Png))
                >> seen.SwapIO(prior => prior.Add(bitmap.Width)).Map(static _ => unit)
                >> IO.lift(Fault.Unless(bitmap.Width is not 5, RhinoReason.Unwritable, bitmap.Width)).Map(static _ => unit));

        await Expect.FailReasonAsync(RhinoHost.Headless(doc => Captures.Save(doc, output, files)), RhinoReason.Unwritable);

        Assert.Equal(Seq(3, 5), seen.Value);
        Assert.Empty(folder.EnumerateFileSystemInfos());
    }

    [Fact]
    public async Task ACancelledStreamEncoderClosesBothOpenedStreamsAndNeverOpensTheThird() {
        await using MemoryStream first = new();
        await using MemoryStream second = new();
        MemoryStream[] streams = [first, second];
        Atom<Seq<int>> opened = Atom(Seq<int>());
        Func<int, IO<Stream>> target = index => opened.SwapIO(prior => prior.Add(index)).Map<Stream>(_ => streams[index]);
        CaptureOutput output = Pictures(static (bitmap, stream) => bitmap.Width is 5 ? IO.fail<Unit>(Errors.Cancelled) : IO.lift(() => bitmap.Save(stream, ImageFormat.Png)));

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
    public async Task AFailedCleanCaptureGivesTheActiveDetailAndTheSelectionBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (RhinoPageView page, Guid detail, Guid selected) = await RhinoHost.RunAsync(IO.lift(() => {
            Guid point = doc.Objects.AddPoint(Point3d.Origin);
            Assert.NotEqual(Guid.Empty, doc.Objects.AddPoint(new Point3d(2, 1, 0)));
            RhinoPageView sheet = Assert.IsType<RhinoPageView>(doc.Views.AddPageView("Proof", 297, 210, setActive: true));
            DetailViewObject drawing = Assert.IsType<DetailViewObject>(sheet.AddDetailView("Plan", new Point2d(20, 20), new Point2d(150, 120), DefinedViewportProjection.Top));
            Assert.True(sheet.SetActiveDetail(drawing.Id));
            Assert.True(doc.Objects.Select(point));
            return (sheet, drawing.Id, point);
        }).OnMainThread);
        IO<(Guid Detail, Seq<Guid> Selected)> shown = IO.lift(() => (page.ActiveDetailId,
            toSeq(doc.Objects.GetSelectedObjects(includeLights: true, includeGrips: false)).Map(static item => item.Id).Strict())).OnMainThread;

        Fault<RhinoReason> refusal = await Expect.FailReasonAsync(Captures.Clean(doc, new ViewportSet.Every(ViewTypeFilter.Page, Details: true),
            shown.Bind(static bare => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, bare)))).OnMainThread, RhinoReason.Declined);

        Assert.Equal((Guid.Empty, Seq<Guid>()), Assert.IsType<(Guid, Seq<Guid>)>(refusal.Subject));
        Assert.Equal((detail, Seq(selected)), await RhinoHost.RunAsync(shown));
    }
}
