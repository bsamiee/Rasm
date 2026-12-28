using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentSourceTests(Fixtures fixtures) {
    [Fact]
    public async Task AFailedBorrowLeavesItsDocumentOpenAndAFailedOwnerClosesIt() {
        Error refusal = Error.New(nameof(AFailedBorrowLeavesItsDocumentOpenAndAFailedOwnerClosesIt));
        Atom<uint> serial = Atom(0u);
        Error failure = await RhinoHost.Headless(doc => (
            from borrowed in new DocumentSource.Live(doc).Use(_ => IO.fail<Unit>(refusal)).Try().Run().As()
            from open in serial.SwapIO(_ => doc.RuntimeSerialNumber)
            from observed in IO.lift(() => {
                Assert.Same(refusal, borrowed.RequireFailure());
                Assert.NotNull(RhinoDoc.FromRuntimeSerialNumber(open));
            })
            select unit) >> IO.fail<Unit>(refusal)).RequireFailureAsync();

        Assert.Same(refusal, failure);
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial.Value)).OnMainThread));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ARegisteredImporterReadsADrawingInItsProportions() {
        FilePath path = FilePath.From(await fixtures.PathAsync("fixture.dwg")).ThrowIfFail();
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from mesh in use(static () => Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 2, 3, 5), 1, 1, 1))
            from added in IO.lift(() => doc.Objects.AddMesh(mesh))
            from written in Calls.Accepted(() => FileDwg.Write(path, doc, new FileDwgWriteOptions()))
            select unit));

        Vector3d extent = await RhinoHost.RunAsync(new DocumentSource.Read(path).Use(static doc =>
            IO.lift(() => Assert.Single(doc.Objects).Geometry.GetBoundingBox(accurate: true).Diagonal).OnMainThread));

        RhinoHost.PointsClose(new Point3d(0.4d, 0.6d, 1d), Point3d.Origin + extent / extent.Z, RhinoMath.SqrtEpsilon);
    }

    // --- [REFUSALS]

    [Fact]
    public async Task AFileWithoutAnImporterAndOptionsOfAnotherFormatAreRefusedByName() {
        FilePath unknown = FilePath.From(await fixtures.PathAsync("fixture.unknownformat")).ThrowIfFail();
        FilePath model = FilePath.From(await fixtures.PathAsync("existing.3dm")).ThrowIfFail();
        ReadFormat drawing = new FileDwgReadOptions { ImportUnreferencedLayers = false };
        await File.WriteAllTextAsync(unknown, "unrecognized", TestContext.Current.CancellationToken);
        await File.WriteAllTextAsync(model, "never read", TestContext.Current.CancellationToken);

        Fault<RhinoReason> foreign = await Expect.FailReasonAsync(new DocumentSource.Read(unknown).Use(static _ => unitIO), RhinoReason.Unsupported);
        Fault<RhinoReason> mistaken = await Expect.FailReasonAsync(new DocumentSource.Read(model, drawing).Use(static _ => unitIO), RhinoReason.Mismatched);

        Assert.Equal(unknown, Assert.IsType<FilePath>(foreign.Subject));
        Assert.Equal((model, drawing), Assert.IsType<(FilePath, ReadFormat)>(mistaken.Subject));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.OSX))]
    public async Task AWindowThatOnlyMacOSCanCloseAgainIsRefusedElsewhereBeforeItOpens() {
        DocumentSource.Window window = new(FilePath.From(await fixtures.PathAsync("absent.3dm")).ThrowIfFail()) { Close = true };
        Fault<RhinoReason> refused = await Expect.FailReasonAsync(window.Use(static _ => unitIO), RhinoReason.Unsupported);
        Assert.Equal(window, refused.Subject);
    }
}
