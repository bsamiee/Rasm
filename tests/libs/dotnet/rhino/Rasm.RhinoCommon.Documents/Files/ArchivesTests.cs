using System.Text.Json;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

public sealed class ArchivesTests(Fixtures fixtures) {
    [Fact]
    public async Task ARefusedArchiveEditLeavesTheOriginalBytesAndNoStagedSibling() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath path = FilePath.From(Path.Combine(folder.FullName, "original.3dm")).ThrowIfFail();
        using File3dm original = new();
        Guid id = original.Objects.AddPoint(new Point3d(3, 5, 7));
        Assert.True(original.Write(path, new File3dmWriteOptions()));
        byte[] before = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        Error refusal = Error.New("Dimension depends on the point");
        Error error = await Archives.Edit(path, file => IO.lift(() => Assert.True(file.Objects.Delete(id)))
            .Bind(_ => IO.fail<Unit>(refusal))).RequireFailureAsync();

        Assert.Same(refusal, error);
        Assert.Equal(path.To(), Assert.Single(Directory.EnumerateFiles(folder.FullName)));
        Assert.Equal(before, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task DisposingTheArchiveStorePublishesAnEnvelopeWithoutReplacingGeometryOrAnUnrelatedSection() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "drawing.3dm")).ThrowIfFail();
        using File3dm original = new();
        Guid id = original.Objects.AddPoint(new Point3d(2, 3, 5));
        original.Strings.SetString("Notes", "North", "Field verified");
        original.Strings.SetString("Views", "Old", """{"at":0,"content":1}""");
        Assert.True(original.Write(path, new File3dmWriteOptions()));
        Instant revised = Instant.FromUtc(2025, 2, 3, 4, 5) + NodaTime.Duration.FromTicks(17);
        StoreCodec<int[]> codec = DictionaryCodec.Info<int[]>();
        int[] cuts = [5, 2, 7];

        bool deleted = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(revised), store =>
            from written in store.Run(Document.Put("Views", "North", cuts, codec, schemaVersion: 4))
            from removed in store.Run(Document.Delete("Views", "Old"))
            select removed));

        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.True(deleted);
        Assert.Equal(id, Assert.Single(reopened.Objects).Id);
        Assert.Equal("Field verified", reopened.Strings.GetValue("Notes", "North"));
        Assert.Equal(["North"], reopened.Strings.GetEntryNames("Views"));
        using JsonDocument envelope = JsonDocument.Parse(reopened.Strings.GetValue("Views", "North"));
        Assert.Equal(4, envelope.RootElement.GetProperty("schema").GetInt32());
        Assert.Equal(revised.ToUnixTimeTicks(), envelope.RootElement.GetProperty("at").GetInt64());
        Assert.Equal(cuts, envelope.RootElement.GetProperty("content").EnumerateArray().Select(static item => item.GetInt32()));
    }

    [Fact]
    public async Task PagingAReopenedShelfKeepsOrdinalOrderAcrossGapsAndDoesNotDecodeFutureSchemas() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "shelf.3dm")).ThrowIfFail();
        using File3dm original = new();
        string[] keys = ["plan-z", "detail", "plan-a", "plan-X", "plan-0"];
        toSeq(keys).Iter(key => original.Strings.SetString("Looks", key, """{"at":0,"schema":6,"content":{"new":[2,3]}}"""));
        Assert.True(original.Write(path, new File3dmWriteOptions()));
        StoreCodec<int> old = DictionaryCodec.Info<int>();
        (Seq<string> page, Stored<Either<EncodedBytes, int>> future) = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue), store =>
            from listed in store.Run(Document.List("Looks", new Page(Prefix: "plan-", After: "plan-0", Limit: 2)))
            from found in store.Run(Document.Get("Looks", "plan-X", old, maxSchemaVersion: 5))
            select (listed.Map(static row => row.Key), Assert.Single(found.ToSeq()))));

        Assert.Equal(keys.Where(static key => key.StartsWith("plan-", StringComparison.Ordinal)).Order(StringComparer.Ordinal).Skip(1).Take(2), page);
        Assert.Equal(Some(6), future.SchemaVersion);
        EncodedBytes bytes = Assert.Single(future.Value.Swap().ToOption().ToSeq());
        using JsonDocument payload = JsonDocument.Parse(bytes.Bytes);
        Assert.Equal([2, 3], payload.RootElement.GetProperty("new").EnumerateArray().Select(static item => item.GetInt32()));
    }

    [Fact]
    public async Task AnUnreadableArchiveCannotBecomeABlankStore() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "broken.3dm")).ThrowIfFail();
        byte[] damaged = "3D Geometry File Format"u8.ToArray();
        await File.WriteAllBytesAsync(path, damaged, TestContext.Current.CancellationToken);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue),
            static store => store.Run(Document.Delete("Views", "Old"))), RhinoReason.Unreadable);

        Assert.Equal(path, Assert.IsType<FilePath>(fault.Subject));
        Assert.True(fault.Inner.IsSome);
        Assert.Equal(damaged, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
    }
}
