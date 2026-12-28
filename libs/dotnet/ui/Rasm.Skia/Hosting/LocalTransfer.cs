using System.Collections.Generic;
using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Skia.Interactions;
using Wacton.Unicolour;

namespace Rasm.Skia.Hosting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LocalTransfer {
    private sealed record Registry(HashMap<EqStringOrdinal, string, DataTransfer> Transfers, Option<string> Clipboard) {
        internal Registry WithClipboard(Option<string> next)
            => Clipboard == next ? this : new(Clipboard.Fold(Transfers, static (values, key) => values.Remove(key)), next);
    }

    public const string Format = "private.interface-transfer";

    private static readonly Atom<Registry> s_registry = Atom(new Registry([], None));

    public static Option<string> Carry(DataTransfer transfer) {
        return transfer is Seq<Seq<Key>> or Unicolour ? Some(Registered()) : None;

        string Registered() {
            string id = Guid.NewGuid().ToString("N");
            _ = s_registry.Swap(held => held with { Transfers = held.Transfers.Add(id, transfer) });
            return id;
        }
    }

    public static Option<DataTransfer> Resolve(Option<string> token, bool clipboard = false) {
        Registry active = clipboard
            ? s_registry.Swap(held => held.Clipboard == token ? held : held.WithClipboard(None))
            : s_registry.Value;
        return token.Bind(active.Transfers.Find);
    }

    public static Fin<Unit> Copied(DataTransfer transfer, Func<Option<string>, Fin<Unit>> write) {
        Option<string> next = Carry(transfer);
        return Try.lift(Fin<Unit> () => write(next)).Run().Match<Fin<Unit>>(
            Succ: result => {
                _ = s_registry.Swap(held => held.WithClipboard(next));
                return result;
            },
            Fail: error => {
                next.Iter(Released);
                return error;
            });
    }

    public static void Released(string token)
        => _ = s_registry.Swap(held => held with { Transfers = held.Transfers.Remove(token) });

    public static Option<DataTransfer> Files(IEnumerable<string> paths) {
        Seq<FileSystemInfo> entries = toSeq(paths).Filter(static path => path.Length > 0)
            .Map(static FileSystemInfo (path) => Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path)).Strict();
        return entries.IsEmpty ? None : Some<DataTransfer>(entries);
    }
}
