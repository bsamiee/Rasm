using System.ComponentModel;
using System.Runtime.Versioning;
using AppKit;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Skia.AppKit;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EtoTransfer {

    // --- [CLIPBOARD]

    public static Fin<Unit> Copy(DataTransfer transfer)
        => EtoPaneHost.Main.Run(() => OperatingSystem.IsMacOS() && Clipboard.Instance.Platform.IsMac ? AppKitPasteboard.Copy(transfer) : Published(transfer));

    private static Fin<Unit> Published(DataTransfer transfer) {
        if (transfer is null or Seq<FileSystemInfo> { IsEmpty: true }) return Fault.Of(SkiaReason.Missing, transfer);
        using DataObject data = new();
        if (EtoAppearance.Wpf(data)) {
            _ = Write(data, transfer, transfer.Lend(copied: true));
            Published(data);
        } else {
            Clipboard.Instance.Clear();
            _ = Write(Clipboard.Instance, transfer, transfer.Lend(copied: true));
        }

        return unit;
    }

    [SupportedOSPlatform("windows")]
    private static void Published(DataObject data) {
        if (data.ControlObject is System.Windows.IDataObject native) System.Windows.Clipboard.SetDataObject(native, copy: true);
    }

    [Description("What the clipboard holds now")]
    public static Option<DataTransfer> Copied => Read(Clipboard.Instance);

    public static Option<DataTransfer> Read(IDataObject source)
        => (OperatingSystem.IsMacOS() ? ReadAppKit(source) : None)
            || DataTransfer.Read(Optional(source.GetString(DataTransfer.Format)))
            || DataTransfer.Files(toSeq(source.Uris ?? []).Where(static uri => uri.IsAbsoluteUri && uri.IsFile).Select(static uri => uri.LocalPath))
            || DataTransfer.Read(Optional(source.Text), () => source.ContainsImage
                ? Optional(source.Image as Bitmap).Map(static picture => SKData.CreateCopy(picture.ToByteArray(ImageFormat.Png))) : None);

    [SupportedOSPlatform("macos")]
    private static Option<DataTransfer> ReadAppKit(IDataObject source)
        => Optional((source as Widget)?.ControlObject as NSPasteboard).Bind(AppKitPasteboard.Read);

    // --- [DRAGGING]

    public static async Task DragAsync(Control source, DataTransfer transfer, DragEffects effects, Image? image = null, PointF? imageOffset = null,
        Option<Func<EditPhase, IO<bool>>> outside = default) {
        using DataObject data = new();
        using UITimer following = new() { Interval = 1d / 60d };
        TaskCompletionSource ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
        try {
            _ = Write(data, transfer, transfer.Lend());
            source.DragEnd += Ended;
            source.UnLoad += Unloaded;
            following.Elapsed += Moved;
            if (outside.IsSome) following.Start();
            if (image is null) source.DoDragDrop(data, effects);
            else source.DoDragDrop(data, effects, image, imageOffset ?? PointF.Empty);

            await ended.Task.ConfigureAwait(true);
        } finally {
            following.Elapsed -= Moved;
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

        void Follow(EditPhase phase) => outside.Iter(follow => ignore(HostFaults.Observed(follow(phase).RunSafe(), nameof(HostRequest.Drag.Outside), None)));
    }

    private static Unit Write(IDataObject target, DataTransfer transfer, Option<string> token) {
        token.Iter(identity => target.SetString(identity, DataTransfer.Format));
        return transfer switch {
            null or Seq<Seq<Key>> => unit,
            string text => ignore(target.Text = text),
            Seq<FileSystemInfo> files => ignore(target.Uris = [.. files.Map(static entry => new Uri(entry.FullName))]),
            Unicolour color => Colored(color),
            SKData picture => ignore(target.Image = new Bitmap(picture.ToArray())),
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
