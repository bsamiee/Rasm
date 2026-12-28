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
    private static CaptureOutput FailingAtTheSecond(Error refusal)
        => new CaptureOutput.Pictures(IterableNE.singleton<PictureSource>(new PictureSource.Made(Seq(3, 5, 7).Map(static width => IO.lift(() => new Bitmap(width, 2))))),
            FileExtension.Create(".png")) {
            Encode = Some<Func<Bitmap, Option<double>, Stream, IO<Unit>>>((bitmap, _, stream) =>
                IO.lift(() => bitmap.Save(stream, ImageFormat.Png)) >> when(bitmap.Width is 5, IO.fail<Unit>(refusal)).As()),
        };

    [Fact]
    public async Task ARefusedSecondPictureLeavesNoFileOfTheFirst() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FileOutput files = new(OutputFolder.Validated(folder.FullName).ThrowIfFail(), Stem.Validated("proof").ThrowIfFail());

        await Expect.FailReasonAsync(RhinoHost.Headless(doc =>
            Captures.Save(doc, FailingAtTheSecond(Fault.Of(RhinoReason.Unwritable, folder.Name)), new CaptureDestination.Files(files))), RhinoReason.Unwritable);

        Assert.Empty(folder.EnumerateFileSystemInfos());
    }

    [Fact]
    public async Task ACancelledSecondPictureClosesBothStreamsAndNeverOpensTheThird() {
        Atom<Seq<MemoryStream>> opened = Atom(Seq<MemoryStream>());
        CaptureDestination.Streams target = new(_ => IO.lift(static () => new MemoryStream()).Bind(stream => opened.SwapIO(held => held.Add(stream)).Map<Stream>(_ => stream)));

        Error failure = await RhinoHost.Headless(doc => Captures.Save(doc, FailingAtTheSecond(Errors.Cancelled), target)).RequireFailureAsync();

        Assert.True(Errors.Cancelled.Is(failure));
        Assert.Equal([false, false], opened.Value.Map(static stream => stream.CanWrite));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFailedCleanCaptureGivesTheActiveDetailAndTheSelectionBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (RhinoPageView page, Guid detail, Guid selected) = await RhinoHost.RunAsync(IO.lift(() => {
            Guid point = doc.Objects.AddPoint(Point3d.Origin);
            Assert.NotEqual(Guid.Empty, doc.Objects.AddPoint(new Point3d(2, 1, 0)));
            RhinoPageView sheet = doc.Views.AddPageView("Proof", 297, 210, setActive: true);
            DetailViewObject drawing = sheet.AddDetailView("Plan", new Point2d(20, 20), new Point2d(150, 120), DefinedViewportProjection.Top);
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
