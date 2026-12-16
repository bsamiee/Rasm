using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

public sealed class FilePathTests(Fixtures fixtures) {
    [Theory]
    [InlineData("../other")]
    [InlineData("book/../other")]
    [InlineData("book//other")]
    [InlineData("book/other.meta")]
    [InlineData("book/.tmp/other")]
    [InlineData("book\\other")]
    [InlineData("book/ other ")]
    public async Task ABlobKeyCannotEscapeItsRootOrAliasAnotherFile(string key) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress address = new(FolderPath.From(folder.FullName).ThrowIfFail());
        await using Store store = await address.Open(IO.pure(NodaTime.Instant.FromUnixTimeSeconds(0))).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Blob.Write(new BlobTarget.Named(key), new BlobSource.Bytes("x"u8.ToArray()))), DataReason.Invalid);
    }
}
