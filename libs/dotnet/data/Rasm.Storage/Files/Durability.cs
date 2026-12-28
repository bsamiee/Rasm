using Microsoft.Win32.SafeHandles;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Durability {
    Atomic,
    Content,
    ContentAndDirectory,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DurabilityFlushes {
    extension(Durability durability) {
        internal IO<Unit> Flush(SafeFileHandle handle, object subject)
            => durability switch {
                Durability.Atomic => unitIO,
                Durability.Content or Durability.ContentAndDirectory => NativeFiles.OffUi(IO.lift(() => NativeFiles.Flush(handle, subject))),
            };

        internal IO<Unit> Flush(FilePath file)
            => durability switch {
                Durability.Atomic => unitIO,
                Durability.Content or Durability.ContentAndDirectory => NativeFiles.OffUi(NativeFiles.Answered(
                    file,
                    use(() => File.OpenHandle(
                            file,
                            FileMode.Open,
                            OperatingSystem.IsWindows() ? FileAccess.Write : FileAccess.Read,
                            FileShare.ReadWrite | FileShare.Delete))
                        .Bind(handle => IO.lift(() => NativeFiles.Flush(handle, file)))
                        .Bracket())),
            };

        internal IO<Unit> Flush(params Seq<FolderPath> folders)
            => when(durability is Durability.ContentAndDirectory && !OperatingSystem.IsWindows(),
                NativeFiles.OffUi(folders.Distinct().Map(static folder => IO.lift(() => NativeFiles.Flush(folder))).RunEvery())).As();
    }
}
