using System.Runtime.Versioning;
using AppKit;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Skia;
using Rasm.Skia.AppKit;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Panels;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EtoTransfer {
    public static Option<DataTransfer> Copied => Read(Clipboard.Instance);

    private static Unit Write(IDataObject target, DataTransfer transfer, Bitmap? image, bool copied = false) {
        transfer.Lend(copied).Iter(identity => target.SetString(identity, DataTransfer.Format));
        return transfer switch {
            null or CarriedItems => unit,
            string text => ignore(target.Text = text),
            Seq<FileSystemInfo> files => ignore(target.Uris = [.. files.Map(static entry => new Uri(entry.FullName))]),
            Unicolour color => Colored(color),
            SKData => ignore(target.Image = image),
        };

        Unit Colored(Unicolour color) {
            Unicolour standard = color.ConvertToConfiguration(Configuration.Default);
            Rgb rgb = standard.Rgb;
            target.SetObject(new Color((float)rgb.R, (float)rgb.G, (float)rgb.B, (float)standard.Alpha.A), DataFormats.Color);
            target.Text = standard.Hex;
            return unit;
        }
    }

    private static Bitmap? Picture(DataTransfer transfer) => transfer is SKData data ? new Bitmap(data.ToArray()) : null;

    // --- [CLIPBOARD]

    public static Fin<Unit> Copy(DataTransfer transfer)
        => EtoPaneHost.Main.Run(() => Try.lift(Fin<Unit> () => OperatingSystem.IsMacOS() && Clipboard.Instance.Platform.IsMac
            ? AppKitPasteboard.Copy(transfer) : Published(transfer)).Run());

    private static Fin<Unit> Published(DataTransfer transfer) {
        if (transfer is null or Seq<FileSystemInfo> { IsEmpty: true }) return Fault.Of(SkiaReason.Missing, transfer);
        using Bitmap? image = Picture(transfer);
        if (EtoAppearance.Wpf(Clipboard.Instance)) {
            using DataObject data = new();
            _ = Write(data, transfer, image, copied: true);
            return Published(data);
        }

        Clipboard.Instance.Clear();
        return Write(Clipboard.Instance, transfer, image, copied: true);
    }

    [SupportedOSPlatform("windows")]
    private static Fin<Unit> Published(DataObject data)
        => data.ControlObject is System.Windows.IDataObject native ? fun(() => System.Windows.Clipboard.SetDataObject(native, copy: true))()
            : Fault.Of(SkiaReason.Refused, data.Platform.ID);

    public static Option<DataTransfer> Read(IDataObject source)
        => (OperatingSystem.IsMacOS() ? ReadAppKit(source) : None)
            || DataTransfer.Read(Optional(source.GetString(DataTransfer.Format)))
            || Optional(source.GetObject<Color?>(DataFormats.Color)).Map(static DataTransfer (color) => new Unicolour(ColourSpace.Rgb, color.R, color.G, color.B, color.A))
            || DataTransfer.Files(toSeq(source.Uris ?? []).Where(static uri => uri.IsAbsoluteUri && uri.IsFile).Select(static uri => uri.LocalPath))
            || DataTransfer.Read(Optional(source.Text), () => source.ContainsImage
                ? Optional(source.Image as Bitmap).Map(static picture => SKData.CreateCopy(picture.ToByteArray(ImageFormat.Png))) : None);

    [SupportedOSPlatform("macos")]
    private static Option<DataTransfer> ReadAppKit(IDataObject source)
        => Optional((source as Widget)?.ControlObject as NSPasteboard).Bind(AppKitPasteboard.Read);

    // --- [DRAGGING]

    extension(DragEffects effects) {
        internal DragEffects Preferred => effects.HasFlag(DragEffects.Copy) ? DragEffects.Copy : effects.HasFlag(DragEffects.Move) ? DragEffects.Move : effects;
    }

    public static async Task DragAsync(Control source, DataTransfer transfer, DragEffects effects, Image? image = null, PointF? imageOffset = null,
        Option<Func<EditPhase, IO<bool>>> outside = default) {
        using Bitmap? picture = Picture(transfer);
        using DataObject data = new();
        using UITimer? following = outside.IsSome ? new() { Interval = 1d / 60d } : null;
        TaskCompletionSource ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
        try {
            _ = Write(data, transfer, picture);
            source.DragEnd += Ended;
            source.UnLoad += Unloaded;
            if (following is not null) {
                following.Elapsed += (_, _) => Follow(EditPhase.Step);
                following.Start();
            }

            if (image is null) source.DoDragDrop(data, effects);
            else source.DoDragDrop(data, effects, image, imageOffset ?? PointF.Empty);

            await ended.Task.ConfigureAwait(true);
        } finally {
            Settle(EditPhase.Cancel);
            source.DragEnd -= Ended;
            source.UnLoad -= Unloaded;
        }

        void Ended(object? sender, DragEventArgs args)
            => Settle(args.Effects is DragEffects.None && !Mouse.Buttons.HasFlag(MouseButtons.Primary) ? EditPhase.Commit : EditPhase.Cancel);

        void Unloaded(object? sender, EventArgs args) => Settle(EditPhase.Cancel);

        void Settle(EditPhase phase) {
            following?.Stop();
            if (ended.TrySetResult()) Follow(phase);
        }

        void Follow(EditPhase phase) => outside.Iter(follow => ignore(HostFaults.Observed(follow(phase).RunSafe(), nameof(HostRequest.Drag.Outside), None)));
    }
}
