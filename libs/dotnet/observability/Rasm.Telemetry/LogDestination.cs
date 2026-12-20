using System.Globalization;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using NLog.Layouts;
using NLog.Targets;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record LogDestination {
    public sealed record File(string Path, long ArchiveAboveSize, FileArchivePeriod ArchiveEvery, int MaxArchiveFiles) : LogDestination {
        public int MaxArchiveDays { get; init; }
    }

    public sealed record StandardError : LogDestination;

    public sealed record Custom(Func<Layout, Target> CreateTarget) : LogDestination;

    public Target Open(Layout layout) => Switch(
        layout,
        file: static (record, file) => new DarwinFileTarget {
            FileName = Layout.FromLiteral(file.Path),
            Layout = record,
            ArchiveAboveSize = file.ArchiveAboveSize,
            ArchiveEvery = file.ArchiveEvery,
            MaxArchiveFiles = file.MaxArchiveFiles,
            MaxArchiveDays = file.MaxArchiveDays,
        },
        standardError: static (record, _) => new ConsoleTarget { StdErr = true, Layout = record },
        custom: static (record, sink) => sink.CreateTarget(record));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class DarwinFileTarget : AtomicFileTarget {
    protected override Stream CreateFileStream(string filePath, int bufferSize) {
        using SafeFileHandle? created = OperatingSystem.IsMacOS() && ConcurrentWrites && KeepFileOpen && !ReplaceFileContentsOnEachWrite
            ? File.OpenHandle(filePath, FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete)
            : null;
        Stream stream = base.CreateFileStream(filePath, bufferSize);
        return created is not null && stream is FileStream file
            ? new AppendStream(file, filePath)
            : stream;
    }

    private sealed partial class AppendStream(FileStream stream, string path) : Stream {
        private readonly SafeFileHandle _handle = stream.SafeFileHandle;

        public override bool CanRead => stream.CanRead;
        public override bool CanSeek => stream.CanSeek;
        public override bool CanWrite => stream.CanWrite;
        public override long Length => stream.Length;
        public override long Position {
            get => stream.Position;
            set => stream.Position = value;
        }

        public override int Read(byte[] buffer, int offset, int count) => stream.Read(buffer, offset, count);
        public override long Seek(long offset, SeekOrigin origin) => stream.Seek(offset, origin);
        public override void SetLength(long value) => stream.SetLength(value);
        public override void Flush() => stream.Flush();
        public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

        public override void Write(ReadOnlySpan<byte> buffer) {
            const int Interrupted = 4;
            nint written;
            do
                written = Append(_handle, in MemoryMarshal.GetReference(buffer), (nuint)buffer.Length);
            while (written < 0 && Marshal.GetLastPInvokeError() == Interrupted);

            _ = written switch {
                < 0 => throw new IOException($"{path}: {Marshal.GetPInvokeErrorMessage(Marshal.GetLastPInvokeError())}"),
                var count when count == buffer.Length => unit,
                _ => throw new NLog.NLogRuntimeException(string.Create(CultureInfo.InvariantCulture, $"Appended {written} of {buffer.Length} log bytes to '{path}'.")),
            };
        }

        protected override void Dispose(bool disposing) {
            if (disposing)
                stream.Dispose();
            base.Dispose(disposing);
        }

        [LibraryImport("libc", EntryPoint = "write", SetLastError = true)]
        private static partial nint Append(SafeFileHandle handle, in byte buffer, nuint count);
    }
}
