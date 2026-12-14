using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Mono.Unix;
using Mono.Unix.Native;

namespace Rasm.RhinoCommon.Document.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FilePublication {

    // --- [WRITES]

    public static IO<Unit> Write(OutputPath path, bool overwrite, Func<FileStream, IO<Unit>> encode)
        => Faulted(path, RhinoReason.Unwritable, IO.liftVAsync(async environment => {
            FileStream stream = new(
                Path.Join(Directory.CreateDirectory(path.Folder).FullName, $"{Path.GetRandomFileName()}.tmp"),
                new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.ReadWrite, Share = FileShare.None, Options = FileOptions.Asynchronous });
            try {
                await using (stream.ConfigureAwait(false))
                    await encode(stream).Bracket().RunAsync(environment).ConfigureAwait(false);

                return await Publish(stream.Name, path, overwrite).RunAsync(environment).ConfigureAwait(false);
            } finally {
                File.Delete(stream.Name);
            }
        }));

    public static IO<Unit> Publish(string staged, OutputPath path, bool overwrite)
        => Faulted(path, RhinoReason.Unwritable,
            (from token in cancelToken
             from live in IO.lift(token.ThrowIfCancellationRequested)
             from placed in overwrite || OperatingSystem.IsWindows()
                 ? IO.lift(() => File.Move(staged, path, overwrite))
                 : IO.lift(() => UnixMarshal.ThrowExceptionForLastErrorIf(Syscall.link(staged, path))) >> IO.lift(() => File.Delete(staged))
             select placed)
            .MapFail(error => !overwrite && error.Exception.Exists(static held =>
                    held is UnixIOException { ErrorCode: Errno.EEXIST } or IOException { HResult: unchecked((int)0x80070050) or unchecked((int)0x800700B7) })
                ? Fault.Of(RhinoReason.Taken, path, inner: error)
                : error));

    internal static IO<T> Faulted<T>(string path, RhinoReason reason, IO<T> access)
        => access.MapFail(error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>() ? Fault.Of(reason, path, inner: error) : error);

    // --- [JSON]

    public static IO<Option<TValue>> Read<TRecord, TValue>(string path, JsonTypeInfo<TRecord> info, Func<TRecord, Fin<TValue>> decode) where TRecord : class
        => use(() => new FileStream(path, new FileStreamOptions { Options = FileOptions.Asynchronous | FileOptions.SequentialScan }))
            .Bind(stream => IO.liftVAsync(environment => JsonSerializer.DeserializeAsync(stream, info, environment.Token)))
            .Bracket()
            .Bind(static record => IO.lift(Conversions.Required(record).Map(Some)))
            .Catch(static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Option<TRecord>.None))
            .Bind(found => found.Traverse(record => IO.lift(() => decode(record))).As())
            .Catch(static error => error.IsExpected || error.HasException<JsonException>(),
                error => IO.fail<Option<TValue>>(Fault.Of(RhinoReason.Unreadable, path, inner: error)));

    public static IO<Unit> Write<TRecord>(OutputPath path, TRecord value, JsonTypeInfo<TRecord> info, bool overwrite = true)
        => Write(path, overwrite, stream => IO.liftAsync(async environment => {
            await JsonSerializer.SerializeAsync(stream, value, info, environment.Token).ConfigureAwait(false);
            return unit;
        }));
}
