using System.Text.Json;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ArchiveAddressTests(Fixtures fixtures) {

    // --- [PERSISTENCE]

    [Fact]
    public async Task EditingAnArchiveStorePreservesItsGeometryAndOtherStringSections() {
        FilePath path = FilePath.From(await fixtures.PathAsync("drawing.3dm")).ThrowIfFail();
        using File3dm original = new();
        Point3d mark = new(2, 3, 5);
        Guid id = original.Objects.AddPoint(mark);
        original.Strings.SetString("Notes", "North", "Field verified");
        original.Strings.SetString("Views", "Old", JsonSerializer.Serialize(new { at = 0, content = 1 }));
        Assert.True(original.Write(path, new File3dmWriteOptions()));
        Instant revised = Instant.FromUtc(2025, 2, 3, 4, 5) + NodaTime.Duration.FromTicks(17);
        StoreCodec<int[]> codec = DictionaryCodec.Info<int[]>();
        int[] cuts = [5, 2, 7];

        bool deleted = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(revised), store =>
            store.Run(Document.Put("Views", "North", cuts, codec, schemaVersion: 4)).Bind(written => store.Run(Document.Delete("Views", "Old")))));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.True(deleted);
        File3dmObject surviving = Assert.Single(reopened.Objects);
        Assert.Equal(id, surviving.Id);
        Assert.Equal(mark, Assert.IsType<Point>(surviving.Geometry).Location);
        Assert.Equal("Field verified", reopened.Strings.GetValue("Notes", "North"));
        Assert.Equal(["North"], reopened.Strings.GetEntryNames("Views"));
        using JsonDocument envelope = JsonDocument.Parse(reopened.Strings.GetValue("Views", "North"));
        Assert.Equal(4, envelope.RootElement.GetProperty("schema").GetInt32());
        Assert.Equal(revised.ToUnixTimeTicks(), envelope.RootElement.GetProperty("at").GetInt64());
        Assert.Equal(cuts, envelope.RootElement.GetProperty("content").EnumerateArray().Select(static item => item.GetInt32()));
    }

    // --- [READS]

    [Theory]
    [InlineData("plan-0", "plan-X", "plan-a")]
    [InlineData("other", "plan-0", "plan-X")]
    public async Task PagingFiltersAndSortsBeforeDecodingOnlyTheRequestedRows(string after, string first, string second) {
        FilePath path = FilePath.From(await fixtures.PathAsync("shelf.3dm")).ThrowIfFail();
        using File3dm original = new();
        original.Strings.SetString("Looks", "plan-z", "damaged");
        original.Strings.SetString("Looks", "plan-a", JsonSerializer.Serialize(new { at = 0, content = 3 }));
        original.Strings.SetString("Looks", "plan-X", JsonSerializer.Serialize(new { at = 0, content = 2 }));
        original.Strings.SetString("Looks", "plan-0", JsonSerializer.Serialize(new { at = 0, content = 1 }));
        original.Strings.SetString("Looks", "plan", "damaged");
        Assert.True(original.Write(path, new File3dmWriteOptions()));

        Seq<Stored<Unit>> page = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue),
            store => store.Run(Document.List("Looks", new Page(Prefix: "plan-", After: after, Limit: 2)))));
        Assert.Equal([first, second], [.. page.Map(static row => row.Key)]);
    }

    [Fact]
    public async Task ReadingAFutureSchemaLeavesItsPayloadOpaqueAndTheArchiveUntouched() {
        FilePath path = FilePath.From(await fixtures.PathAsync("future.3dm")).ThrowIfFail();
        using File3dm original = new();
        original.Strings.SetString("Looks", "Plan", JsonSerializer.Serialize(new { at = 0, schema = 6, content = new { @new = Seq(2, 3) } }));
        Assert.True(original.Write(path, new File3dmWriteOptions()));
        byte[] before = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        StoreCodec<int> old = DictionaryCodec.Info<int>();
        Envelope<Stored<int>, Stored<EncodedBytes>> found = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue),
            store => store.Run(Document.Get("Looks", "Plan", old, maxSchemaVersion: 5))));

        Stored<EncodedBytes> future = Assert.IsType<Envelope<Stored<int>, Stored<EncodedBytes>>.Newer>(found).Raw;
        Assert.Equal(Some(6), future.SchemaVersion);
        EncodedBytes bytes = future.Value;
        using JsonDocument payload = JsonDocument.Parse(bytes.Bytes);
        Assert.Equal([2, 3], payload.RootElement.GetProperty("new").EnumerateArray().Select(static item => item.GetInt32()));
        Assert.Equal(before, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task AnUnreadableArchiveCannotBecomeABlankStore() {
        FilePath path = FilePath.From(await fixtures.PathAsync("broken.3dm")).ThrowIfFail();
        byte[] damaged = "3D Geometry File Format"u8.ToArray();
        await File.WriteAllBytesAsync(path, damaged, TestContext.Current.CancellationToken);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue),
            static store => store.Run(Document.Delete("Views", "Old"))), RhinoReason.Unreadable);

        Assert.Equal(path, Assert.IsType<FilePath>(fault.Subject));
        Assert.True(fault.Inner.IsSome);
        Assert.Equal(damaged, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
    }
}
