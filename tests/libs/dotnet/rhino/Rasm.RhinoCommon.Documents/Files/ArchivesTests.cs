using CsCheck;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ArchivesTests(Fixtures fixtures) {

    // --- [PUBLICATION]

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

    // --- [ATTACHMENTS]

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

    // --- [BUFFERS]

    [Fact]
    public void ArchiveReadsRespectTheSliceRegardlessOfAlignment()
        => Gen.Int[1, 16].Select(Gen.Int[0, 16]).Sample(static (prefix, suffix) => {
            using File3dm model = new();
            Guid marker = model.Objects.AddPoint(new Point3d(3, 5, 7));
            byte[] encoded = model.ToByteArray();
            byte[] framed = [.. Enumerable.Repeat((byte)0xff, prefix), .. encoded, .. Enumerable.Repeat((byte)0xff, suffix)];

            Guid read = Archives.Use(new ArchiveSource.Buffered(framed.AsMemory(prefix, encoded.Length)),
                static archive => IO.pure(Assert.Single(archive.Model.Objects).Id)).Run();

            Assert.Equal(marker, read);
        }, iter: 16);
}
