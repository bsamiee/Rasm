#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
#endif
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
#if !WINDOWS
using Rhino.DocObjects;
#endif
using Rhino.FileIO;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Documents.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentSourceTests(Fixtures fixtures) {

    // --- [BORROWING]

    [Fact]
    public async Task AFailedBorrowLeavesItsOwnerUsableUntilTheOuterScopeEnds() {
        Error refusal = Error.New(nameof(AFailedBorrowLeavesItsOwnerUsableUntilTheOuterScopeEnds));
        (uint serial, Fin<Guid> failure, Guid mark) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from failed in new DocumentSource.Live(doc).Use(held => IO.lift(() => held.Objects.AddPoint(Point3d.Origin))
                .Bind(_ => IO.fail<Guid>(refusal))).Try().Run().As()
            select (doc.RuntimeSerialNumber, failed, Assert.Single(doc.Objects).Id)));

        Assert.Same(refusal, failure.RequireFailure());
        Assert.NotEqual(Guid.Empty, mark);
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial)).OnMainThread));
    }

    [Fact]
    public async Task AFailedFixtureAttachesItsModelAndReleasesTheOriginalDocument() {
        Fixture<RhinoDoc> fixture = await RhinoHost.Document.RunAsync(TestContext.Current.CancellationToken);
        Point3d position = new(2d, 3d, 5d);
        try {
            (uint serial, Guid point) = await RhinoHost.RunAsync(IO.lift(() =>
                (fixture.Value.RuntimeSerialNumber, fixture.Value.Objects.AddPoint(position))).OnMainThread);

            await fixture.Settle(TestResult.Failed).RunAsync(CancellationToken.None);

            TestAttachment attachment = Assert.Single(TestContext.Current.Attachments?.Values ?? []);
            using File3dm model = Assert.IsType<File3dm>(File3dm.FromByteArray(attachment.AsByteArray().ByteArray));
            File3dmObject saved = Assert.Single(model.Objects, entry => entry.Attributes.ObjectId == point);
            Assert.Equal(position, Assert.IsType<Point>(saved.Geometry).Location);
            Assert.Null(await RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial)).OnMainThread));

            await fixture.Settle(TestResult.Failed).RunAsync(CancellationToken.None);
            Assert.Same(attachment, Assert.Single(TestContext.Current.Attachments?.Values ?? []));
        } finally {
            await fixture.Settle(TestResult.Passed).RunAsync(CancellationToken.None);
        }
    }

    // --- [IMPORTERS]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ARegisteredDwgImporterSuppliesTheModelAndARefusedConsumerStillReleasesIt() {
        FilePath path = FilePath.From(await fixtures.PathAsync("fixture.dwg")).ThrowIfFail();
        BoundingBox bounds = new(Point3d.Origin, new Point3d(2, 3, 5));
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from mesh in use(() => Mesh.CreateFromBox(bounds, 1, 1, 1))
            from added in IO.lift(() => doc.Objects.AddMesh(mesh))
            from written in Calls.Accepted(() => FileDwg.Write(path, doc, new FileDwgWriteOptions()))
            select unit));

        Error refusal = Error.New(nameof(ARegisteredDwgImporterSuppliesTheModelAndARefusedConsumerStillReleasesIt));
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
        FilePath path = FilePath.From(await fixtures.PathAsync("fixture.unknownformat")).ThrowIfFail();
        await File.WriteAllTextAsync(path, "unrecognized model", TestContext.Current.CancellationToken);
        Fault<RhinoReason> refused = await Expect.FailReasonAsync(new DocumentSource.Read(path).Use(static _ => unitIO), RhinoReason.Unsupported);
        Assert.Equal(path, Assert.IsType<FilePath>(refused.Subject));
    }

    [Fact]
    public async Task DwgOptionsCannotBeSilentlyIgnoredWhenOpeningA3dm() {
        FilePath path = FilePath.From(await fixtures.PathAsync("existing.3dm")).ThrowIfFail();
        using File3dm model = new();
        model.Objects.AddPoint(Point3d.Origin);
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        ReadFormat format = new FileDwgReadOptions { ImportUnreferencedLayers = false };

        Fault<RhinoReason> refused = await Expect.FailReasonAsync(
            new DocumentSource.Read(path, format).Use(static _ => unitIO), RhinoReason.Mismatched);

        Assert.Equal((path, format), Assert.IsType<(FilePath, ReadFormat)>(refused.Subject));
    }

    // --- [WINDOWS]

#if !WINDOWS
    [Fact(Timeout = 30000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.OSX))]
    public async Task AWindowOwnsOnlyTheNewDocumentAndNeverClosesItForANestedBorrower() {
        FilePath path = FilePath.From(await fixtures.PathAsync("window.3dm")).ThrowIfFail();
        using File3dm model = new();
        Guid id = model.Objects.AddPoint(new Point3d(1, 2, 3));
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        DocumentSource.Window owner = new(path) { Close = true };
        (uint serial, uint reused, Fin<Unit> conflict, Guid present) = await RhinoHost.RunAsync(owner.Use(opened =>
            (from ready in IO.lift(() => Assert.NotEmpty(opened.Views))
             from reused in new DocumentSource.Window(path).Use(static held => IO.pure(held.RuntimeSerialNumber))
             from refused in owner.Use(static _ => unitIO).Try().Run().As()
             select (opened.RuntimeSerialNumber, reused, refused, Assert.IsType<PointObject>(opened.Objects.FindId(id)).Id)).OnMainThread))
            .WaitAsync(TestContext.Current.CancellationToken);

        Assert.Equal(serial, reused);
        Expect.FailedReason(conflict, RhinoReason.Taken);
        Assert.Equal(id, present);
        Assert.Null(await RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial)).OnMainThread));
    }
#else
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ClosingAWindowCannotReplaceTheActiveDocumentOnWindows() {
        FilePath path = FilePath.From(await fixtures.PathAsync("unopened.3dm")).ThrowIfFail();
        using File3dm model = new();
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        _ = await fixtures.TakeAsync(RhinoHost.Document);
        (uint? active, Fin<Unit> result, uint? after) = await RhinoHost.RunAsync((
            from before in IO.lift(static () => RhinoDoc.ActiveDoc?.RuntimeSerialNumber)
            from attempt in new DocumentSource.Window(path) { Close = true }.Use(static _ => unitIO).Try().Run().As()
            select (before, attempt, RhinoDoc.ActiveDoc?.RuntimeSerialNumber)).OnMainThread);
        Expect.FailedReason(result, RhinoReason.Unsupported);
        Assert.NotNull(active);
        Assert.Equal(active, after);
    }
#endif
}
