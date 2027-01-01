using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Storage.Files;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class ModelFiles {
    internal static async ValueTask<FilePath> ModelAsync(this Fixtures fixtures, string name, Action<File3dm>? populate = null) {
        FilePath path = await fixtures.FileAsync(name);
        using File3dm model = new();
        populate?.Invoke(model);
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        return path;
    }
}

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

    // --- [IMPORTERS]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ARegisteredDwgImporterSuppliesTheModelAndARefusedConsumerStillReleasesIt() {
        FilePath path = await fixtures.FileAsync("fixture.dwg");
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
        FilePath path = await fixtures.FileAsync("fixture.unknownformat");
        await File.WriteAllTextAsync(path, "unrecognized model", TestContext.Current.CancellationToken);
        Fault<RhinoReason> refused = await Expect.FailReasonAsync(new DocumentSource.Read(path).Use(static _ => unitIO), RhinoReason.Unsupported);
        Assert.Equal(path, Assert.IsType<FilePath>(refused.Subject));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AModelThatIsNewerOrCutShortIsRefusedWithItsReasonAndNeverOpensInPart(bool newer) {
        const int VersionStart = 24;
        const int VersionEnd = 32;
        FilePath path = await fixtures.ModelAsync("received.3dm", static model => {
            using PointCloud cloud = new([.. Enumerable.Range(0, 1000).Select(static at => new Point3d(at, 0, 0))]);
            model.Objects.AddPointCloud(cloud);
        });
        byte[] whole = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        byte[] received = newer ? [.. whole[..VersionStart], .. System.Text.Encoding.ASCII.GetBytes($"{990,VersionEnd - VersionStart}"), .. whole[VersionEnd..]] : whole[..(whole.Length / 2)];
        await File.WriteAllBytesAsync(path, received, TestContext.Current.CancellationToken);

        Fault<RhinoReason> refused = await Expect.FailReasonAsync(new DocumentSource.Read(path).Use(static _ => unitIO), newer ? RhinoReason.Newer : RhinoReason.Unreadable);

        Assert.Equal(path, Assert.IsType<FilePath>(refused.Subject));
    }

    [Fact]
    public async Task DwgOptionsCannotBeSilentlyIgnoredWhenOpeningA3dm() {
        FilePath path = await fixtures.ModelAsync("existing.3dm", static model => model.Objects.AddPoint(Point3d.Origin));
        ReadFormat format = new FileDwgReadOptions { ImportUnreferencedLayers = false };

        Fault<RhinoReason> refused = await Expect.FailReasonAsync(
            new DocumentSource.Read(path, format).Use(static _ => unitIO), RhinoReason.Mismatched);

        Assert.Equal((path, format), Assert.IsType<(FilePath, ReadFormat)>(refused.Subject));
    }

    // --- [WINDOWS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.OSX))]
    public async Task AWindowThatOnlyMacOSCanCloseAgainIsRefusedElsewhereAndLeavesTheActiveDocument() {
        DocumentSource.Window window = new(await fixtures.ModelAsync("unopened.3dm")) { Close = true };
        (uint? active, Fin<Unit> result, uint? after) = await RhinoHost.InDocumentAsync(fixtures, _ =>
            from before in IO.lift(static () => RhinoDoc.ActiveDoc?.RuntimeSerialNumber)
            from attempt in window.Use(static _ => unitIO).Try().Run().As()
            select (before, attempt, RhinoDoc.ActiveDoc?.RuntimeSerialNumber));

        Assert.Equal(window, Expect.FailedReason(result, RhinoReason.Unsupported).Subject);
        Assert.Equal(active, after);
    }
}
