using Microsoft.VisualStudio.Threading;
using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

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

        _ = await Expect.FailReasonAsync(write, DataReason.Taken);
        Assert.Equal("winner", await File.ReadAllTextAsync(target, token));
        Assert.Equal(target, FilePath.From(Assert.Single(Directory.EnumerateFiles(target.Folder.To(), "*", SearchOption.AllDirectories))).ThrowIfFail());
    }

    [Fact(Timeout = 15000)]
    public async Task AFailedEncodingWithBufferedBytesReleasesItsStagingFileOnTheThreadThatAwaitsIt() {
        FilePath target = FilePath.From(await fixtures.PathAsync("frame")).ThrowIfFail();
        IO<Unit> write = FilePublication.Write(target, stream =>
            IO.liftAsync(env => stream.WriteAsync("buffered"u8.ToArray(), env.Token).AsTask().ToUnit()) >> IO.fail<Unit>(Fault.Of(DataReason.Invalid, target)));

        Fin<Unit> outcome = await Task.Factory.StartNew(() => new JoinableTaskContext().Factory.Run(() => Expect.RunSafeAsync(write)),
            TestContext.Current.CancellationToken, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        _ = Expect.FailedReason(outcome, DataReason.Invalid);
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
        ], FileWriteMode.Overwrite), DataReason.NotFound);
        Assert.Equal("previous", await File.ReadAllTextAsync(At("first"), token));
        Assert.False(File.Exists(At("second")));
        Assert.False(File.Exists(At("third")));
    }

    [Fact]
    public async Task TargetsDifferingOnlyByCaseAreRefusedBeforeEitherIsWritten() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath At(string name) => FilePath.From(Path.Join(folder.FullName, name)).ThrowIfFail();
        await File.WriteAllTextAsync(At("upper"), "first", token);
        await File.WriteAllTextAsync(At("lower"), "second", token);

        _ = await Expect.FailReasonAsync(FilePublication.Together([(At("upper"), At("A.txt")), (At("lower"), At("a.txt"))], FileWriteMode.Overwrite), DataReason.Invalid);
        Assert.False(File.Exists(At("A.txt")));
        Assert.False(File.Exists(At("a.txt")));
    }
}
