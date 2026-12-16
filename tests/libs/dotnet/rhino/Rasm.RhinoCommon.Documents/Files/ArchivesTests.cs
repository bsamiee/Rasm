using System.Text.Json;
using NodaTime;
using Rasm.Data;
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
        Error refusal = Error.New(nameof(ARefusedArchiveEditLeavesTheOriginalBytesAndNoStagedSibling));
        Error error = await Archives.Edit(path, file => IO.lift(() => Assert.True(file.Objects.Delete(id)))
            .Bind(_ => IO.fail<Unit>(refusal))).RequireFailureAsync();

        Assert.Same(refusal, error);
        Assert.Equal(path, FilePath.From(Assert.Single(folder.EnumerateFiles()).FullName).ThrowIfFail());
        Assert.Equal(before, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task DisposingTheArchiveStorePublishesAnEnvelopeWithoutReplacingGeometryOrAnUnrelatedSection() {
        FilePath path = FilePath.From(await fixtures.PathAsync("drawing.3dm")).ThrowIfFail();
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
    public async Task PagingFiltersAndSortsBeforeDecodingOnlyTheRequestedRows() {
        FilePath path = FilePath.From(await fixtures.PathAsync("shelf.3dm")).ThrowIfFail();
        using File3dm original = new();
        original.Strings.SetString("Looks", "plan-z", "damaged");
        original.Strings.SetString("Looks", "plan-a", """{"at":0,"content":3}""");
        original.Strings.SetString("Looks", "plan-X", """{"at":0,"content":2}""");
        original.Strings.SetString("Looks", "plan-0", "damaged");
        original.Strings.SetString("Looks", "plank", "damaged");
        Assert.True(original.Write(path, new File3dmWriteOptions()));

        Seq<Stored<Unit>> page = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue),
            static store => store.Run(Document.List("Looks", new Page(Prefix: "plan-", After: "plan-0", Limit: 2)))));
        Assert.Equal(["plan-X", "plan-a"], page.Map(static row => row.Key).ToArray());
    }

    [Fact]
    public async Task ReadingAFutureSchemaLeavesItsPayloadOpaqueAndTheArchiveUntouched() {
        FilePath path = FilePath.From(await fixtures.PathAsync("future.3dm")).ThrowIfFail();
        using File3dm original = new();
        original.Strings.SetString("Looks", "Plan", """{"at":0,"schema":6,"content":{"new":[2,3]}}""");
        Assert.True(original.Write(path, new File3dmWriteOptions()));
        byte[] before = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        StoreCodec<int> old = DictionaryCodec.Info<int>();
        Option<Stored<Either<EncodedBytes, int>>> found = await RhinoHost.RunAsync(new ArchiveAddress(path).Use(IO.pure(Instant.MinValue),
            store => store.Run(Document.Get("Looks", "Plan", old, maxSchemaVersion: 5))));

        Stored<Either<EncodedBytes, int>> future = Assert.Single(found.ToSeq());
        Assert.Equal(Some(6), future.SchemaVersion);
        EncodedBytes bytes = Assert.Single(future.Value.Swap().ToOption().ToSeq());
        using JsonDocument payload = JsonDocument.Parse(bytes.Bytes);
        Assert.Equal([2, 3], payload.RootElement.GetProperty("new").EnumerateArray().Select(static item => item.GetInt32()));
        Assert.Equal(before, await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task ExtractionRefusesCollidingBasenamesBeforePublishingEitherAttachment() {
        FilePath first = FilePath.From(await fixtures.PathAsync("Sheet.bin")).ThrowIfFail();
        FilePath second = FilePath.From(await fixtures.PathAsync("sheet.bin")).ThrowIfFail();
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        await File.WriteAllBytesAsync(first, new byte[] { 1 }, TestContext.Current.CancellationToken);
        await File.WriteAllBytesAsync(second, new byte[] { 2 }, TestContext.Current.CancellationToken);
        using File3dm model = new();
        Assert.True(model.EmbeddedFiles.Add(first));
        Assert.True(model.EmbeddedFiles.Add(second));

        await Expect.FailReasonAsync(Archives.Extract(model, FolderPath.From(folder.FullName).ThrowIfFail()), RhinoReason.Repeated);
        Assert.Empty(folder.EnumerateFileSystemInfos());
    }

    [Fact]
    public async Task ABufferedArchiveReadsOnlyTheSuppliedSlice() {
        using File3dm model = new();
        Guid id = model.Objects.AddPoint(new Point3d(3, 5, 7));
        byte[] bytes = model.ToByteArray();
        byte[] envelope = [0xff, 0x80, .. bytes, 0xff];
        Guid read = await RhinoHost.RunAsync(Archives.Use(new ArchiveSource.Buffered(envelope.AsMemory(2, bytes.Length)),
            static archive => IO.pure(Assert.Single(archive.Model.Objects).Id)));
        Assert.Equal(id, read);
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
