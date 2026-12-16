using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests;

public sealed class DocumentSourceTests(Fixtures fixtures) {
    [Fact]
    public async Task AFailedBorrowLeavesItsOwnerUsableUntilTheOuterScopeEnds() {
        Error refusal = Error.New("Import declined");
        (uint serial, Fin<Guid> failure, Guid mark) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from failed in new DocumentSource.Live(doc).Use(held => IO.lift(() => held.Objects.AddPoint(Point3d.Origin))
                .Bind(_ => IO.fail<Guid>(refusal))).Try().runFin.As()
            select (doc.RuntimeSerialNumber, failed, Assert.Single(doc.Objects).Id)));

        Assert.Same(refusal, failure.RequireFailure());
        Assert.NotEqual(Guid.Empty, mark);
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial)).OnMainThread));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ARegisteredDwgImporterSuppliesTheModelAndARefusedConsumerStillReleasesIt() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "fixture.dwg")).ThrowIfFail();
        BoundingBox bounds = new(Point3d.Origin, new Point3d(2, 3, 5));
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from mesh in use(() => Mesh.CreateFromBox(bounds, 1, 1, 1))
            from added in IO.lift(() => doc.Objects.AddMesh(mesh))
            from written in Products.Accepted(() => FileDwg.Write(path, doc, new FileDwgWriteOptions()))
            select unit));

        Error refusal = Error.New("Rejected survey");
        Atom<uint> serial = Atom(0u);
        Error failure = await new DocumentSource.Read(path).Use(doc => IO.lift(() => {
            serial.Swap(_ => doc.RuntimeSerialNumber);
            BoundingBox imported = Assert.Single(doc.Objects).Geometry.GetBoundingBox(accurate: true);
            Assert.Equal(2d / 5d, imported.Diagonal.X / imported.Diagonal.Z, RhinoMath.SqrtEpsilon);
            Assert.Equal(3d / 5d, imported.Diagonal.Y / imported.Diagonal.Z, RhinoMath.SqrtEpsilon);
        }).Bind(_ => IO.fail<Unit>(refusal)).OnMainThread).RequireFailureAsync();

        Assert.Same(refusal, failure);
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial.Value)).OnMainThread));
    }

    [Fact]
    public async Task AFileThatExistsButHasNoImporterIsUnsupported() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "fixture.unknownformat")).ThrowIfFail();
        await File.WriteAllTextAsync(path, "unrecognized model", TestContext.Current.CancellationToken);
        await Expect.FailReasonAsync(new DocumentSource.Read(path).Use(static _ => unitIO), RhinoReason.Unsupported);
    }

#if !WINDOWS
    [Fact(Timeout = 30000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AWindowOwnsOnlyTheNewDocumentAndNeverClosesItForANestedBorrower() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "window.3dm")).ThrowIfFail();
        using File3dm model = new();
        Guid id = model.Objects.AddPoint(new Point3d(1, 2, 3));
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        DocumentSource.Window owner = new(path, WindowClose.Close);
        (uint serial, uint reused, Fin<Unit> conflict, Guid present) = await RhinoHost.RunAsync(owner.Use(opened =>
            (from ready in IO.lift(() => Assert.NotEmpty(opened.Views))
             from reused in new DocumentSource.Window(path).Use(static held => IO.pure(held.RuntimeSerialNumber))
             from refused in owner.Use(static _ => unitIO).Try().runFin.As()
             select (opened.RuntimeSerialNumber, reused, refused, opened.Objects.FindId(id).Id)).OnMainThread));

        Assert.Equal(serial, reused);
        Expect.FailedReason(conflict, RhinoReason.Taken);
        Assert.Equal(id, present);
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial)).OnMainThread));
    }
#else
    [Fact]
    public async Task ClosingAWindowCannotReplaceTheActiveDocumentOnWindows() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "unopened.3dm")).ThrowIfFail();
        await Expect.FailReasonAsync(new DocumentSource.Window(path, WindowClose.Close).Use(static _ => unitIO), RhinoReason.Unsupported);
    }
#endif
}
