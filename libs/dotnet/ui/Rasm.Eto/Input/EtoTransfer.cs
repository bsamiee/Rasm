using System.Collections.Generic;
using System.Runtime.Versioning;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using LanguageExt.ClassInstances;
using Rasm.Eto.Styling;
using Rasm.Skia;
using Rasm.Skia.Parts;
using Wacton.Unicolour;

namespace Rasm.Eto.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EtoTransfer {

    // --- [CLIPBOARD]

    public static Unit Copy(Transfer transfer) {
        return PaneHost.OnUi(() => transfer is Transfer.Files { Entries.IsEmpty: true }
            ? Fault.Of(SkiaReason.Missing, transfer)
            : Publish(Clipboard.Instance)).ThrowIfFail();

        Fin<Unit> Publish(Clipboard clipboard)
            => OperatingSystem.IsMacOS() && clipboard.Platform.IsMac
                ? AppKitTransfer.Copy(transfer)
                : LocalTransfer.Copied(transfer, token => {
                    using DataObject data = new();
                    return EtoAppearance.Wpf(data) && PublishWpf(data, transfer, token) ? unit : Replace();

                    Unit Replace() {
                        clipboard.Clear();
                        return Write(clipboard, transfer, token);
                    }
                });
    }

    [SupportedOSPlatform("windows")]
    private static bool PublishWpf(DataObject data, Transfer transfer, Option<string> token) {
        if (data.ControlObject is not System.Windows.IDataObject native) return false;
        _ = Write(data, transfer, token);
        System.Windows.Clipboard.SetDataObject(native, copy: true);
        return true;
    }

    public static Option<Transfer> Read(IDataObject source) {
        bool clipboard = source is Clipboard;
        return OperatingSystem.IsMacOS() && source is Widget { ControlObject: AppKit.NSPasteboard board }
            ? AppKitTransfer.Read(board, () => ReadFiles(source), clipboard)
            : LocalTransfer.Resolve(Optional(source.GetString(LocalTransfer.Format)), clipboard)
                || ReadFiles(source)
                || Optional(source.Text).Map(static Transfer (text) => new Transfer.Text(text));
    }

    private static Option<Transfer> ReadFiles(IDataObject source)
        => Files(toSeq(source.Uris ?? []).Where(static uri => uri.IsAbsoluteUri && uri.IsFile).Select(static uri => uri.LocalPath));

    internal static Option<Transfer> Files(IEnumerable<string> paths) {
        Seq<FileSystemInfo> entries = toSeq(paths).Filter(static path => path.Length > 0)
            .Map(static FileSystemInfo (path) => Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path)).Strict();
        return entries.IsEmpty ? None : new Transfer.Files(entries);
    }

    // --- [DRAGGING]

    public static async Task DragAsync(Control source, Transfer transfer, DragEffects effects, Image? image = null, PointF? imageOffset = null) {
        using DataObject data = new();
        Option<string> token = LocalTransfer.Carry(transfer);
        TaskCompletionSource ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
        try {
            _ = Write(data, transfer, token);
            source.DragEnd += Ended;
            source.UnLoad += Unloaded;
            if (image is null) source.DoDragDrop(data, effects);
            else source.DoDragDrop(data, effects, image, imageOffset ?? PointF.Empty);

            await ended.Task.ConfigureAwait(true);
        } finally {
            token.Iter(LocalTransfer.Released);
            source.DragEnd -= Ended;
            source.UnLoad -= Unloaded;
        }

        void Ended(object? sender, DragEventArgs args) => ended.TrySetResult();

        void Unloaded(object? sender, EventArgs args) => ended.TrySetResult();
    }

    private static Unit Write(IDataObject target, Transfer transfer, Option<string> token) {
        token.Iter(identity => target.SetString(identity, LocalTransfer.Format));
        return transfer switch {
            Transfer.Keys => unit,
            Transfer.Text text => ignore(target.Text = text.Value),
            Transfer.Files files => ignore(target.Uris = [.. files.Entries.Map(static entry => new Uri(entry.FullName))]),
            Transfer.Color color => Colored(color.Value),
        };

        Unit Colored(Unicolour color) {
            Unicolour standard = color.ConvertToConfiguration(Configuration.Default);
            if (target is Widget { Platform.IsMac: true }) {
                Rgb rgb = standard.Rgb;
                target.SetObject(new Color((float)rgb.R, (float)rgb.G, (float)rgb.B, (float)standard.Alpha.A), DataFormats.Color);
            }

            target.Text = standard.Hex;
            return unit;
        }
    }
}

internal static class LocalTransfer {
    private sealed record Registry(HashMap<EqStringOrdinal, string, Transfer> Transfers, Option<string> Clipboard) {
        internal Registry WithClipboard(Option<string> next)
            => Clipboard == next ? this : new(Clipboard.Fold(Transfers, static (values, key) => values.Remove(key)), next);
    }

    internal static string Format { get; } = typeof(LocalTransfer).ToString();

    private static readonly Atom<Registry> s_registry = Atom(new Registry([], None));

    internal static Option<string> Carry(Transfer transfer) {
        return transfer is Transfer.Keys or Transfer.Color ? Some(Registered()) : None;

        string Registered() {
            string id = Guid.NewGuid().ToString("N");
            _ = s_registry.Swap(held => held with { Transfers = held.Transfers.Add(id, transfer) });
            return id;
        }
    }

    internal static Option<Transfer> Resolve(Option<string> token, bool clipboard = false) {
        Registry active = clipboard
            ? s_registry.Swap(held => held.Clipboard == token ? held : held.WithClipboard(None))
            : s_registry.Value;
        return token.Bind(active.Transfers.Find);
    }

    internal static Fin<Unit> Copied(Transfer transfer, Func<Option<string>, Fin<Unit>> write) {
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

    internal static void Released(string token)
        => _ = s_registry.Swap(held => held with { Transfers = held.Transfers.Remove(token) });
}
