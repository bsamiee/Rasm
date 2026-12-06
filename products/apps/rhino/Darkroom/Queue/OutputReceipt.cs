using System.Security.Cryptography;
using Mono.Unix;
using Mono.Unix.Native;
using Rasm.Rhino;
using Rasm.Rhino.Document.Files;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FileIdentity(ulong Device, ulong Inode, long Bytes) {
    public static Option<FileIdentity> Read(OutputPath path) {
        if (Syscall.lstat(path, out Stat attributes) is 0)
            return Conversions.Present(
                (attributes.st_mode & FilePermissions.S_IFMT) is FilePermissions.S_IFREG,
                new FileIdentity(attributes.st_dev, attributes.st_ino, attributes.st_size));

        Errno error = Stdlib.GetLastError();
        if (error is not Errno.ENOENT)
            UnixMarshal.ThrowExceptionForError(error);
        return None;
    }
}

internal sealed record OutputReceipt(string Destination, FileIdentity File, string Digest) {
    public static Fin<OutputReceipt> Of(OutputPath destination, OutputPath staged) =>
        FileIdentity.Read(staged).ToFin(Fault.Of(DarkroomReason.Missing, (string)staged))
            .Map(file => new OutputReceipt(destination, file, Hashed(staged)));

    public bool Owns(OutputPath path) =>
        FileIdentity.Read(path).Exists(found => found == File && string.Equals(Digest, Hashed(path), StringComparison.Ordinal));

    private static string Hashed(OutputPath path) {
        using FileStream stream = System.IO.File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(stream));
    }
}

internal sealed record RenderedOutputs(Guid Session, Duration Elapsed, Seq<OutputReceipt> Receipts);

internal sealed record FramePublication(SequenceNumber Frame, Guid Stage, Seq<string> Destinations) {
    public Option<RenderedOutputs> Rendered { get; init; }

    public OutputPath Staged(OutputPath path) => OutputPath.Of(Path.Join(Folder(path), Path.GetFileName(path))).ThrowIfFail();

    public IO<Unit> Open() =>
        from paths in IO.lift(Paths)
        from created in paths.Map(Folder).Distinct().TraverseM(static folder => IO.lift(() => Directory.CreateDirectory(folder))).As()
        select unit;

    public IO<FramePublication> Encoded(Guid session, Duration duration) =>
        from paths in IO.lift(Paths)
        from found in IO.lift(paths.Traverse(path => OutputReceipt.Of(path, Staged(path))).As())
        select this with { Rendered = Some(new RenderedOutputs(session, duration, found)) };

    public IO<Duration> Published(bool overwrite) =>
        (from rendered in IO.lift(Rendered.ToFin(Fault.Of(DarkroomReason.Unsaved, Frame)))
         from paths in IO.lift(Paths)
         from matched in IO.lift(Fault.Unless(rendered.Receipts.Map(static receipt => receipt.Destination) == Destinations, DarkroomReason.Unsaved, Frame))
         from prepared in IO.lift(paths.Zip(rendered.Receipts).Traverse(row => Placement(row.First, row.Second, overwrite)).As())
         from placed in prepared.Somes().TraverseM(row => Publish(row.Staged, row.Destination, overwrite)).As()
         from cleared in Clear()
         select rendered.Elapsed).Uninterruptible();

    public IO<Unit> Clear() =>
        from paths in IO.lift(Paths)
        from removed in paths.TraverseM(path => IO.lift(() => {
            OutputPath staged = Staged(path);
            if (Rendered.ForAll(held => held.Receipts.Exists(receipt => string.Equals(receipt.Destination, path, StringComparison.Ordinal) && receipt.Owns(staged))))
                File.Delete(staged);
        })).As()
        from pruned in paths.Map(Folder).Distinct().TraverseM(static folder => IO.lift(() => {
            if (Directory.Exists(folder) && !Directory.EnumerateFileSystemEntries(folder).Any())
                Directory.Delete(folder);
        }).Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(unit))).As()
        select unit;

    private Fin<Seq<OutputPath>> Paths() => Destinations.Traverse(OutputPath.Of).As();

    private string Folder(OutputPath path) => Path.Join(path.Folder, $".darkroom-{Stage:N}");

    private Fin<Option<(OutputPath Staged, OutputPath Destination)>> Placement(OutputPath destination, OutputReceipt receipt, bool overwrite) =>
        destination switch {
            var path when receipt.Owns(path) => Option<(OutputPath, OutputPath)>.None,
            var path when !overwrite && Path.Exists(path) => Fault.Of(RhinoReason.Taken, (string)path),
            var path => Staged(path) switch {
                var staged => Fault.Unless(receipt.Owns(staged), DarkroomReason.Missing, (string)staged).Map(_ => Some((staged, destination))),
            },
        };

    private static IO<Unit> Publish(OutputPath staged, OutputPath destination, bool overwrite) =>
        IO.lift(() => {
            if (overwrite)
                File.Move(staged, destination, overwrite: true);
            else {
                UnixMarshal.ThrowExceptionForLastErrorIf(Syscall.link(staged, destination));
                File.Delete(staged);
            }
        }).MapFail(error => error.Exception.Case is UnixIOException { ErrorCode: Errno.EEXIST }
            ? Fault.Of(RhinoReason.Taken, (string)destination, inner: error)
            : Fault.Of(RhinoReason.Unwritable, (string)destination, inner: error));
}
