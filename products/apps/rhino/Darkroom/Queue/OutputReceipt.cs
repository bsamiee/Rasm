using System.Security.Cryptography;
using Mono.Unix.Native;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FileIdentity(ulong Device, ulong Inode, long Bytes) {
    public static IO<Option<FileIdentity>> Read(OutputPath path)
        => IO.lift(() => (Syscall.lstat(path, out Stat attributes), Stdlib.GetLastError()) switch {
            (0, _) when (attributes.st_mode & FilePermissions.S_IFMT) is FilePermissions.S_IFREG => Fin.Succ(Some(new FileIdentity(attributes.st_dev, attributes.st_ino, attributes.st_size))),
            (0, _) or (_, Errno.ENOENT) => Option<FileIdentity>.None,
            (_, var error) => Fault.Of(DarkroomReason.SystemCall, (nameof(Syscall.lstat), (string)path, error)),
        });
}

internal sealed record OutputReceipt(string Destination, FileIdentity File, string Digest) {
    public static IO<OutputReceipt> Of(OutputPath destination, OutputPath staged)
        => from found in FileIdentity.Read(staged)
           from file in IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, (string)staged)))
           from digest in Hashed(staged)
           select new OutputReceipt(destination, file, digest);

    public IO<bool> Names(OutputPath path) => FileIdentity.Read(path).Map(found => found == Some(File));

    public IO<bool> Owns(OutputPath path)
        => iff(Names(path), Hashed(path).Map(digest => string.Equals(Digest, digest, StringComparison.Ordinal)), IO.pure(value: false)).As();

    private static IO<string> Hashed(OutputPath path)
        => use(() => new FileStream(path, new FileStreamOptions { BufferSize = 1 << 20, Options = FileOptions.SequentialScan }))
            .Bind(static stream => IO.lift(() => Convert.ToHexString(SHA256.HashData(stream)))).Bracket();
}

internal sealed record RenderedOutputs(Guid Session, NodaTime.Duration Elapsed, Seq<OutputReceipt> Receipts);

internal sealed record FramePublication(SequenceNumber Frame, Guid Stage, Seq<string> Destinations) {
    public Option<RenderedOutputs> Rendered { get; init; }

    public OutputPath Staged(OutputPath path) => OutputPath.Of(Path.Join(Folder(path), Path.GetFileName(path))).ThrowIfFail();

    public IO<Unit> Open()
        => IO.lift(Paths).Bind(paths => paths.Map(Folder).Distinct().TraverseM(static folder => IO.lift(() => Directory.CreateDirectory(folder))).As().Map(unit));

    public IO<FramePublication> Encoded(Guid session, NodaTime.Duration duration)
        => from paths in IO.lift(Paths)
           from found in paths.TraverseM(path => OutputReceipt.Of(path, Staged(path))).As()
           select this with { Rendered = Some(new RenderedOutputs(session, duration, found)) };

    public IO<NodaTime.Duration> Recovered()
        => from paths in IO.lift(Paths)
           from intact in paths.Zip(Rendered.ToSeq().Bind(static rendered => rendered.Receipts)).TraverseM(row => when(
               row.Second.Names(Staged(row.First)),
               row.Second.Owns(Staged(row.First)).Bind(owned => IO.lift(Fault.Unless(owned, DarkroomReason.Missing, (string)Staged(row.First))))).As()).As()
           from elapsed in Published(overwrite: false)
           select elapsed;

    public IO<NodaTime.Duration> Published(bool overwrite)
        => (from rendered in IO.lift(Rendered.ToFin(Fault.Of(DarkroomReason.Unsaved, Frame)))
            from paths in IO.lift(Paths)
            from matched in IO.lift(Fault.Unless(rendered.Receipts.Map(static receipt => receipt.Destination) == Destinations, DarkroomReason.Unsaved, Frame))
            from prepared in paths.Zip(rendered.Receipts).TraverseM(row => Placement(row.First, row.Second, overwrite)).As()
            from placed in prepared.Somes().TraverseM(row => FilePublication.Publish(row.Staged, row.Destination, overwrite)).As()
            from cleared in Clear()
            select rendered.Elapsed).Uninterruptible();

    public IO<Unit> Clear()
        => from paths in IO.lift(Paths)
           from removed in paths.TraverseM(path => when(Discards(path, Staged(path)), IO.lift(() => File.Delete(Staged(path)))).As()).As()
           from pruned in paths.Map(Folder).Distinct().TraverseM(static folder => when(
               IO.lift(() => Directory.Exists(folder) && !Directory.EnumerateFileSystemEntries(folder).Any()),
               IO.lift(() => Directory.Delete(folder))).As() | @catch(static error => error.HasException<DirectoryNotFoundException>(), IO.pure(unit))).As()
           select unit;

    private Fin<Seq<OutputPath>> Paths() => Destinations.Traverse(OutputPath.Of).As();

    private string Folder(OutputPath path) => Path.Join(path.Folder, $".darkroom-{Stage:N}");

    private IO<bool> Discards(OutputPath path, OutputPath staged)
        => Rendered.Match(
            Some: held => held.Receipts.Find(receipt => string.Equals(receipt.Destination, path, StringComparison.Ordinal)).Match(Some: receipt => receipt.Owns(staged), None: static () => IO.pure(value: false)),
            None: static () => IO.pure(value: true));

    private IO<Option<(OutputPath Staged, OutputPath Destination)>> Placement(OutputPath destination, OutputReceipt receipt, bool overwrite)
        => iff(
            receipt.Owns(destination),
            IO.pure(Option<(OutputPath Staged, OutputPath Destination)>.None),
            from free in IO.lift(() => Fault.Unless(overwrite || !Path.Exists(destination), RhinoReason.Taken, (string)destination))
            let staged = Staged(destination)
            from named in receipt.Names(staged)
            from held in IO.lift(Fault.Unless(named, DarkroomReason.Missing, (string)staged))
            select Some((staged, destination))).As();
}
