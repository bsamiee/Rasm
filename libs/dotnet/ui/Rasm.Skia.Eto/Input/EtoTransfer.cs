using System.Runtime.Versioning;
using AppKit;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Skia.AppKit.Input;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Wacton.Unicolour;

namespace Rasm.Skia.Eto.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EtoTransfer {

    // --- [CLIPBOARD]

    public static Unit Copy(DataTransfer transfer) {
        return UiThread.Run(() => transfer is DataTransfer.Files { Entries.IsEmpty: true }
            ? Fault.Of(SkiaReason.Missing, transfer)
            : Publish(Clipboard.Instance)).ThrowIfFail();

        Fin<Unit> Publish(Clipboard clipboard)
            => OperatingSystem.IsMacOS() && clipboard.Platform.IsMac
                ? PublishAppKit(transfer)
                : LocalTransfer.Copied(transfer, token => {
                    using DataObject data = new();
                    return EtoAppearance.Wpf(data) && PublishWpf(data, transfer, token) ? unit : Replace();

                    Unit Replace() {
                        clipboard.Clear();
                        return Write(clipboard, transfer, token);
                    }
                });
    }

    [SupportedOSPlatform("macos")]
    private static Fin<Unit> PublishAppKit(DataTransfer transfer) => AppKitPasteboard.Copy(transfer);

    [SupportedOSPlatform("windows")]
    private static bool PublishWpf(DataObject data, DataTransfer transfer, Option<string> token) {
        if (data.ControlObject is not System.Windows.IDataObject native) return false;
        _ = Write(data, transfer, token);
        System.Windows.Clipboard.SetDataObject(native, copy: true);
        return true;
    }

    public static Option<DataTransfer> Read(IDataObject source)
        => (OperatingSystem.IsMacOS() ? ReadAppKit(source) : None)
            || LocalTransfer.Resolve(Optional(source.GetString(LocalTransfer.Format)), source is Clipboard)
            || ReadFiles(source)
            || Optional(source.Text).Map(static DataTransfer (text) => new DataTransfer.Text(text));

    [SupportedOSPlatform("macos")]
    private static Option<DataTransfer> ReadAppKit(IDataObject source)
        => Optional((source as Widget)?.ControlObject as NSPasteboard).Bind(board => AppKitPasteboard.Read(board, source is Clipboard));

    private static Option<DataTransfer> ReadFiles(IDataObject source)
        => LocalTransfer.Files(toSeq(source.Uris ?? []).Where(static uri => uri.IsAbsoluteUri && uri.IsFile).Select(static uri => uri.LocalPath));

    // --- [DRAGGING]

    public static async Task DragAsync(Control source, DataTransfer transfer, DragEffects effects, Image? image = null, PointF? imageOffset = null,
        Option<Func<EditPhase, IO<bool>>> outside = default) {
        using DataObject data = new();
        using UITimer following = new() { Interval = 1d / 60d };
        Option<string> token = LocalTransfer.Carry(transfer);
        TaskCompletionSource ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
        try {
            _ = Write(data, transfer, token);
            source.DragEnd += Ended;
            source.UnLoad += Unloaded;
            following.Elapsed += Moved;
            if (outside.IsSome) following.Start();
            if (image is null) source.DoDragDrop(data, effects);
            else source.DoDragDrop(data, effects, image, imageOffset ?? PointF.Empty);

            await ended.Task.ConfigureAwait(true);
        } finally {
            following.Elapsed -= Moved;
            token.Iter(LocalTransfer.Released);
            source.DragEnd -= Ended;
            source.UnLoad -= Unloaded;
        }

        void Moved(object? sender, EventArgs args) => Follow(EditPhase.Step);

        void Ended(object? sender, DragEventArgs args)
            => Settle(args.Effects is DragEffects.None && !Mouse.Buttons.HasFlag(MouseButtons.Primary) ? EditPhase.Commit : EditPhase.Cancel);

        void Unloaded(object? sender, EventArgs args) => Settle(EditPhase.Cancel);

        void Settle(EditPhase phase) {
            following.Stop();
            if (ended.TrySetResult()) Follow(phase);
        }

        void Follow(EditPhase phase) => outside.Iter(follow => ignore(UiThread.Observed(follow(phase).RunSafe(), nameof(HostRequest.Drag.Outside), None)));
    }

    private static Unit Write(IDataObject target, DataTransfer transfer, Option<string> token) {
        token.Iter(identity => target.SetString(identity, LocalTransfer.Format));
        return transfer switch {
            DataTransfer.Keys => unit,
            DataTransfer.Text text => ignore(target.Text = text.Value),
            DataTransfer.Files files => ignore(target.Uris = [.. files.Entries.Map(static entry => new Uri(entry.FullName))]),
            DataTransfer.Color color => Colored(color.Value),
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
