using Microsoft.VisualStudio.Threading;
using Rasm.Storage.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilePublicationTests(Fixtures fixtures) {
    [Fact]
    public async Task CreateNewCannotReplaceAFileThatAppearedDuringEncoding() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath target = FilePath.From(await fixtures.PathAsync("frame")).ThrowIfFail();
        IO<Unit> write = FilePublication.Write(target, stream => IO.liftVAsync(async env => {
            await stream.WriteAsync("loser"u8.ToArray(), env.Token).ConfigureAwait(false);
            await File.WriteAllTextAsync(target, "winner", env.Token).ConfigureAwait(false);
            return unit;
        }), FileWriteMode.CreateNew);

        _ = await Expect.FailReasonAsync(write, StorageReason.Taken);
        Assert.Equal("winner", await File.ReadAllTextAsync(target, token));
        Assert.Equal(target, FilePath.From(Assert.Single(Directory.EnumerateFiles(target.Folder.To(), "*", SearchOption.AllDirectories))).ThrowIfFail());
    }

    [Fact(Timeout = 15000)]
    public async Task AFailedEncodingWithBufferedBytesReleasesItsStagingFileOnTheThreadThatAwaitsIt() {
        FilePath target = FilePath.From(await fixtures.PathAsync("frame")).ThrowIfFail();
        IO<Unit> write = FilePublication.Write(target, stream =>
            IO.liftAsync(env => stream.WriteAsync("buffered"u8.ToArray(), env.Token).AsTask().ToUnit()) >> IO.fail<Unit>(Fault.Of(StorageReason.Invalid, target)));

        CancellationToken token = TestContext.Current.CancellationToken;
        Fin<Unit> outcome = await Task.Factory.StartNew(() => {
            using JoinableTaskContext context = new(Thread.CurrentThread, new SingleThreadedSynchronizationContext());
            return context.Factory.Run(() => Expect.RunSafeAsync(write));
        }, token, TaskCreationOptions.LongRunning, TaskScheduler.Default).WaitAsync(token);
        _ = Expect.FailedReason(outcome, StorageReason.Invalid);
        Assert.Empty(Directory.EnumerateFiles(target.Folder.To(), "*", SearchOption.AllDirectories));
    }

    [Fact]
    public async Task CancellationAfterTheFirstBlockLeavesOnlyThePreviousEdition() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(token);
        FilePath target = FilePath.From(await fixtures.PathAsync("frame")).ThrowIfFail();
        await File.WriteAllTextAsync(target, "original", token);
        IO<Unit> write = FilePublication.Write(target, stream => IO.liftVAsync(async env => {
            await stream.WriteAsync("partial"u8.ToArray(), env.Token).ConfigureAwait(false);
            await cancellation.CancelAsync().ConfigureAwait(false);
            env.Token.ThrowIfCancellationRequested();
            return unit;
        }));

        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => write.RunAsync(cancellation.Token).AsTask());
        Assert.Equal("original", await File.ReadAllTextAsync(target, token));
        Assert.Equal(target, FilePath.From(Assert.Single(Directory.EnumerateFiles(target.Folder.To(), "*", SearchOption.AllDirectories))).ThrowIfFail());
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
        ], FileWriteMode.Overwrite), StorageReason.NotFound);
        Assert.Equal("previous", await File.ReadAllTextAsync(At("first"), token));
        Assert.False(File.Exists(At("second")));
        Assert.False(File.Exists(At("third")));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task FilesAWriterAddsBesideItsOwnArriveWithItOrNotAtAll(bool cancelled) {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath At(string name) => FilePath.From(Path.Join(folder.FullName, name)).ThrowIfFail();
        await File.WriteAllTextAsync(At("chair.obj"), "old mesh", token);
        await File.WriteAllTextAsync(At("chair.mtl"), "old finish", token);
        BlobSource.PathWriter mesh = new(path => IO.lift(() => {
            File.WriteAllText(path, "mesh");
            File.WriteAllText(Path.ChangeExtension(path, ".mtl"), "finish");
            File.WriteAllText(Path.Join(Directory.CreateDirectory(Path.Join(path.Folder.To(), "maps")).FullName, "oak.png"), "oak");
        })) { Output = PathOutput.WithSiblings };
        BlobSource.PathWriter model = new(path => cancelled ? IO.fail<Unit>(Errors.Cancelled) : IO.lift(() => {
            Assert.Equal(folder.FullName, path.Folder.To());
            File.WriteAllText(path, "model");
        })) { Output = PathOutput.RelativeToFolder };

        (string Name, string Text)[] expected = cancelled
            ? [("chair.mtl", "old finish"), ("chair.obj", "old mesh")]
            : [("chair.3dm", "model"), ("chair.mtl", "finish"), ("chair.obj", "mesh"), ("maps/oak.png", "oak")];

        Fin<Unit> result = await Expect.RunSafeAsync(FilePublication.Together([(At("chair.obj"), mesh), (At("chair.3dm"), model)], FileWriteMode.Overwrite));

        Assert.Equal(cancelled, result.IsFail);
        Assert.Equal(expected, toSeq(Directory.EnumerateFiles(folder.FullName, "*", SearchOption.AllDirectories))
            .Map(path => (Name: Path.GetRelativePath(folder.FullName, path).Replace('\\', '/'), Text: File.ReadAllText(path)))
            .OrderBy(static file => file.Name, StringComparer.Ordinal)
            .ToArray());
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task PublicationDistinguishesIndependentCaseVariantsFromAliasedDestinations(bool linked) {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath At(string name) => FilePath.From(Path.Join(folder.FullName, name)).ThrowIfFail();
        string live = Directory.CreateDirectory(Path.Join(folder.FullName, "live")).FullName;
        string other = linked ? Directory.CreateSymbolicLink(Path.Join(folder.FullName, "alias"), live).FullName : live;
        FilePath original = At("live/A.txt");
        FilePath second = FilePath.From(Path.Join(other, linked ? "A.txt" : "a.txt")).ThrowIfFail();
        await File.WriteAllTextAsync(At("one"), "first", token);
        await File.WriteAllTextAsync(At("two"), "second", token);
        await File.WriteAllTextAsync(original, "old", token);

        bool aliases = File.Exists(second);
        Fin<Unit> result = await Expect.RunSafeAsync(FilePublication.Together([(At("one"), original), (At("two"), second)], FileWriteMode.Overwrite));
        Assert.True(result.Match(Succ: _ => !aliases, Fail: error => aliases && StorageReason.Invalid.IsCauseOf(error)));
        Assert.Equal(aliases ? "old" : "first", await File.ReadAllTextAsync(original, token));
        Assert.Equal("first", await File.ReadAllTextAsync(aliases ? At("one") : original, token));
        Assert.Equal("second", await File.ReadAllTextAsync(aliases ? At("two") : second, token));
    }
}
