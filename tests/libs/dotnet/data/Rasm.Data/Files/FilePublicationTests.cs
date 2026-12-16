using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Data.Tests.Files;

public sealed class FilePublicationTests(Fixtures fixtures) {
    [Fact]
    public async Task CreateNewCannotReplaceAFileThatAppearedDuringEncoding() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath target = FilePath.From(Path.Join(folder.FullName, "frame")).ThrowIfFail();
        IO<Unit> write = FilePublication.Write(target, stream => IO.liftVAsync(async env => {
            await stream.WriteAsync("loser"u8.ToArray(), env.Token).ConfigureAwait(false);
            await File.WriteAllTextAsync(target, "winner", env.Token).ConfigureAwait(false);
            return unit;
        }), FileWriteMode.CreateNew);

        _ = await Expect.FailReasonAsync(write, DataReason.Taken);
        Assert.Equal("winner", await File.ReadAllTextAsync(target, token));
        Assert.Equal(target.To(), Assert.Single(Directory.EnumerateFiles(folder.FullName, "*", SearchOption.AllDirectories)));
    }

    [Fact]
    public async Task CancellationAfterTheFirstBlockLeavesOnlyThePreviousEdition() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(token);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath target = FilePath.From(Path.Join(folder.FullName, "frame")).ThrowIfFail();
        await File.WriteAllTextAsync(target, "original", token);
        IO<Unit> write = FilePublication.Write(target, stream => IO.liftVAsync(async env => {
            await stream.WriteAsync("partial"u8.ToArray(), env.Token).ConfigureAwait(false);
            await cancellation.CancelAsync().ConfigureAwait(false);
            env.Token.ThrowIfCancellationRequested();
            return unit;
        }));

        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => write.RunAsync(cancellation.Token).AsTask());
        Assert.Equal("original", await File.ReadAllTextAsync(target, token));
        Assert.Equal(target.To(), Assert.Single(Directory.EnumerateFiles(folder.FullName, "*", SearchOption.AllDirectories)));
    }

    [Fact]
    public async Task ALostLastInputRollsBackBothAReplacementAndANewDestination() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath At(string name) => FilePath.From(Path.Join(folder.FullName, name)).ThrowIfFail();
        await File.WriteAllTextAsync(At("first"), "previous", token);
        await File.WriteAllTextAsync(At("one"), "changed", token);
        await File.WriteAllTextAsync(At("two"), "added", token);

        _ = await Expect.FailReasonAsync(FilePublication.Together([
            (At("one"), At("first")), (At("two"), At("second")), (At("missing"), At("third")),
        ], FileWriteMode.Overwrite), DataReason.NotFound);
        Assert.Equal("previous", await File.ReadAllTextAsync(At("first"), token));
        Assert.False(File.Exists(At("second")));
        Assert.False(File.Exists(At("third")));
    }
}
