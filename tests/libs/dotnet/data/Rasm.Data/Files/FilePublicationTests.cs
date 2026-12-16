using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Data.Tests.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FilePublicationTests(Fixtures fixtures) {

    [Fact]
    public async Task FilePublicationPreservesExistingContentUntilOverwriteIsAllowed() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath target = FilePath.From(Path.Join(folder.FullName, "sub", "artifact.txt")).ThrowIfFail();
        Func<Stream, IO<Unit>> replace = FilePublication.Writing("replaced"u8.ToArray());

        await FilePublication.Write(target, FilePublication.Writing("first"u8.ToArray()), FileWriteMode.CreateNew).RunAsync(token);
        Assert.Equal("first", await File.ReadAllTextAsync(target, token));

        _ = await Expect.FailReasonAsync(FilePublication.Write(target, replace, FileWriteMode.CreateNew), DataReason.Taken);
        Assert.Equal("first", await File.ReadAllTextAsync(target, token));
        Assert.Equal(target.To(), Assert.Single(Directory.EnumerateFiles(target.Folder)));

        await FilePublication.Write(target, replace, FileWriteMode.Overwrite).RunAsync(token);
        Assert.Equal("replaced", await File.ReadAllTextAsync(target, token));
        Assert.Equal(target.To(), Assert.Single(Directory.EnumerateFiles(target.Folder)));
    }

    [Fact]
    public async Task FilePublicationCancelsEncodingAndKeepsTheExistingFile() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(token);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath target = FilePath.From(Path.Join(folder.FullName, "artifact.txt")).ThrowIfFail();
        await File.WriteAllTextAsync(target, "original", token);

        IO<Unit> write = FilePublication.Write(target, stream => IO.liftVAsync(async environment => {
            await stream.WriteAsync("partial"u8.ToArray(), environment.Token).ConfigureAwait(false);
            await cancellation.CancelAsync().ConfigureAwait(false);
            Assert.True(environment.Token.IsCancellationRequested);
            environment.Token.ThrowIfCancellationRequested();
            return unit;
        }));
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => write.RunAsync(cancellation.Token).AsTask());

        Assert.Equal("original", await File.ReadAllTextAsync(target, token));
        Assert.Equal(target.To(), Assert.Single(Directory.EnumerateFiles(folder.FullName)));
    }
}
