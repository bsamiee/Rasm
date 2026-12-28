using System.Text;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchiveAddressTests(Fixtures fixtures) {
    [Fact]
    public async Task EditingAnArchiveStorePreservesItsGeometryAndOtherStringSections() {
        FilePath path = FilePath.From(await fixtures.PathAsync("drawing.3dm")).ThrowIfFail();
        using File3dm original = new();
        Point3d mark = new(2, 3, 5);
        Guid id = original.Objects.AddPoint(mark);
        original.Strings.SetString("Notes", "North", "Field verified");
        original.Strings.SetString("Views", "Old", """{"at":0,"content":[1]}""");
        Assert.True(original.Write(path, new File3dmWriteOptions()));
        Instant revised = Instant.FromUtc(2025, 2, 3, 4, 5) + NodaTime.Duration.FromTicks(17);
        DocumentSet<int[]> views = new("Views", RhinoJson.Info<int[]>(), WriteVersion: 4);

        bool deleted = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(revised), store =>
            store.Run(views.Put("North", [5, 2, 7])).Bind(_ => store.Run(Document.Delete(views.Name, "Old")))));

        Assert.True(deleted);
        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject surviving = Assert.Single(reopened.Objects);
        Assert.Equal((id, mark), (surviving.Id, Assert.IsType<Point>(surviving.Geometry).Location));
        Assert.Equal("Field verified", reopened.Strings.GetValue("Notes", "North"));
        Assert.Equal(["North"], reopened.Strings.GetEntryNames("Views"));
        Assert.Equal("""{"schema":4,"at":17385555000000017,"content":[5,2,7]}""", reopened.Strings.GetValue("Views", "North"));
    }

    [Fact]
    public async Task ReadingAnArchiveStoreOpensTheRequestedRowsAloneAndLeavesANewerOneAndTheArchiveUntouched() {
        const string Newer = """{"new":[2,3]}""";
        FilePath path = FilePath.From(await fixtures.PathAsync("shelf.3dm")).ThrowIfFail();
        using File3dm original = new();
        original.Strings.SetString("Looks", "plan-z", "damaged");
        original.Strings.SetString("Looks", "plan-a", """{"at":0,"content":3}""");
        original.Strings.SetString("Looks", "plan-X", $$"""{"at":0,"schema":6,"content":{{Newer}}}""");
        original.Strings.SetString("Looks", "plan-0", """{"at":0,"content":1}""");
        original.Strings.SetString("Looks", "plan", "damaged");
        Assert.True(original.Write(path, new File3dmWriteOptions()));
        byte[] before = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        DocumentSet<int> looks = new("Looks", RhinoJson.Info<int>(), new SchemaRange(Maximum: 5));

        (Seq<Stored<Unit>> first, Seq<Stored<Unit>> next, Option<DocumentEntry<int>> found) = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue), store =>
            from first in store.Run(Document.List("Looks", new Page(Prefix: "plan-", After: "other", Limit: 2)))
            from next in store.Run(Document.List("Looks", new Page(Prefix: "plan-", After: "plan-0", Limit: 2)))
            from found in store.Run(looks.Read("plan-X"))
            select (first, next, found)));

        Assert.Equal(["plan-0", "plan-X"], first.Map(static row => row.Key));
        Assert.Equal(["plan-X", "plan-a"], next.Map(static row => row.Key));
        Stored<EncodedBytes> raw = Assert.IsType<DocumentEntry<int>.Incompatible>(Assert.Single(found.ToSeq())).Raw;
        EncodedBytes content = raw.Value;
        Assert.Equal((Some(6), Newer), (raw.SchemaVersion, Encoding.UTF8.GetString(content.Bytes.Span)));
        Assert.Equal(before, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task AnUnreadableArchiveCannotBecomeABlankStore() {
        FilePath path = FilePath.From(await fixtures.PathAsync("broken.3dm")).ThrowIfFail();
        byte[] damaged = "3D Geometry File Format"u8.ToArray();
        await File.WriteAllBytesAsync(path, damaged, TestContext.Current.CancellationToken);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue),
            static store => store.Run(Document.Delete("Views", "Old"))), RhinoReason.Unreadable);

        Assert.Equal((path, true), (Assert.IsType<FilePath>(fault.Subject), fault.Inner.IsSome));
        Assert.Equal(damaged, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
    }
}
