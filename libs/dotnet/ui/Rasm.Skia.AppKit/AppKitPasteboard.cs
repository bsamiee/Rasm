using System.Diagnostics;
using AppKit;
using CoreGraphics;
using Foundation;
using ImageIO;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitDragging : NSObject, INSDraggingSource {
    private HashMap<nint, Func<EditPhase, IO<bool>>> _followed;
    private Option<(nint Sequence, nint ChangeCount, Option<DataTransfer> Value)> _read;

    internal AppKitDragging() { }
    internal AppKitDragging(NativeHandle handle) : base(handle) { }

    internal Option<DataTransfer> Read(nint sequence, NSPasteboard board) {
        nint count = board.ChangeCount;
        return _read.Filter(held => held.Sequence == sequence && held.ChangeCount == count).Match(
            Some: static held => held.Value,
            None: () => {
                Option<DataTransfer> resolved = AppKitPasteboard.Read(board);
                _read = Some((sequence, count, resolved));
                return resolved;
            });
    }

    internal void Finished(nint sequence) => _read = _read.Filter(held => held.Sequence != sequence);

    // --- [SOURCE]

    internal Fin<Unit> Begun(NSView source, NSEvent dragged, HostRequest.Drag request, Option<NSImage> preview) {
        using NSImage? image = preview.ValueUnsafe();
        return AppKitPasteboard.Written(request.Transfer, copied: false, writers => writers
            .Traverse(writer => use(() => new NSDraggingItem(writer))).As()
            .Bind(items => IO.lift(() => {
                SKPoint at = request.At;
                items.Iter(item => item.DraggingFrame = new CGRect(at.X, at.Y, 1, 1));
                preview.Iter(picture => items.Head.Iter(item => item.SetDraggingFrame(
                    new CGRect(at.X - picture.Size.Width / 2, at.Y - picture.Size.Height / 2, picture.Size.Width, picture.Size.Height), picture)));
                return Optional(source.BeginDraggingSession([.. items], dragged, this)).ToFin(Fault.Of(SkiaReason.Refused, request.Pane))
                    .Map(session => request.Outside.Iter(outside => _followed = _followed.Add(session.DraggingSequenceNumber, outside)));
            })).Bracket().RunSafe());
    }

    [Export("draggingSession:sourceOperationMaskForDraggingContext:")]
    public NSDragOperation Masked(NSDraggingSession session, NSDraggingContext context)
        => context switch {
            NSDraggingContext.WithinApplication => NSDragOperation.Copy | NSDragOperation.Move,
            NSDraggingContext.OutsideApplication => Read(session.DraggingSequenceNumber, session.DraggingPasteboard)
                .Exists(static transfer => transfer is CarriedItems) ? NSDragOperation.None : NSDragOperation.Copy,
        };

    [Export("draggingSession:movedToPoint:")]
    public void Moved(NSDraggingSession session, CGPoint _)
        => _followed.Find(session.DraggingSequenceNumber).Iter(outside =>
            session.AnimatesToStartingPositionsOnCancelOrFail = !Followed(outside, EditPhase.Step));

    [Export("draggingSession:endedAtPoint:operation:")]
    public void Ended(NSDraggingSession session, CGPoint _, NSDragOperation operation) {
        nint sequence = session.DraggingSequenceNumber;
        Option<Func<EditPhase, IO<bool>>> ended = _followed.Find(sequence);
        _followed = _followed.Remove(sequence);
        Finished(sequence);
        ended.Iter(outside =>
            ignore(Followed(outside, operation is NSDragOperation.None && NSEvent.CurrentPressedMouseButtons is 0u ? EditPhase.Commit : EditPhase.Cancel)));
    }

    private static bool Followed(Func<EditPhase, IO<bool>> outside, EditPhase phase)
        => HostFaults.Observed(IO.lift(() => outside(phase)).Flatten().RunSafe(), nameof(HostRequest.Drag.Outside), None).IfFail(alternative: false);

    // --- [CLEANUP]

    protected override void Dispose(bool disposing) {
        try {
            if (!disposing) return;
            HashMap<nint, Func<EditPhase, IO<bool>>> followed = _followed;
            (_followed, _read) = ([], None);
            followed.Iter(static (_, outside) => ignore(Followed(outside, EditPhase.Cancel)));
        } finally {
            base.Dispose(disposing);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppKitPasteboard {
    private static readonly Class s_url = new(typeof(NSUrl));

    internal static string[] Kinds => [DataTransfer.Format, Named(NSPasteboardType.FileUrl), Named(NSPasteboardType.Color), Named(NSPasteboardType.String),
        Named(NSPasteboardType.Png), Named(NSPasteboardType.Tiff)];

    internal static bool IsText(string kind) => string.Equals(kind, Named(NSPasteboardType.String), StringComparison.Ordinal);
    private static string Named(NSPasteboardType type) => type.GetConstant()?.ToString() ?? throw new UnreachableException();

    // --- [READING]

    public static Option<DataTransfer> Read(NSPasteboard board)
        => DataTransfer.Read(Optional(board.GetStringForType(DataTransfer.Format)))
            || ReadFiles(board)
            || ReadColor(board)
            || DataTransfer.Read(Text(board), () => ReadPicture(board));

    internal static Option<string> Text(NSPasteboard board) => Optional(board.GetStringForType(Named(NSPasteboardType.String)));

    private static Option<DataTransfer> ReadFiles(NSPasteboard board) => board.GetAvailableTypeFromArray([Named(NSPasteboardType.FileUrl)]) is null
            ? (Option<DataTransfer>)None
            : toSeq(board.ReadObjectsForClasses([s_url], options: null)).Traverse(static item => use(() => item)).As()
            .Map(static items => DataTransfer.Files(items.Choose(static item => item is NSUrl { IsFileUrl: true } url ? Optional(url.FilePathUrl?.Path ?? url.Path) : None)))
            .Bracket().Run();

    private static Option<DataTransfer> ReadColor(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([Named(NSPasteboardType.Color)]) is null) return None;
        using NSColor? color = NSColor.FromPasteboard(board);
        return Optional(color).Bind(AppKitAppearance.Tone).Map(static DataTransfer (tone) => tone);
    }

    private static Option<SKData> ReadPicture(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([Named(NSPasteboardType.Png), Named(NSPasteboardType.Tiff)]) is not { } type) return None;
        using NSData? data = board.GetDataForType(type);
        return Optional(data).Bind(static held => Png(held, static encoded => SKData.CreateCopy(encoded.Bytes, encoded.Length)));
    }

    private static Option<T> Png<T>(NSData data, Func<NSData, T> consume) where T : notnull {
        using CGImageSource? source = CGImageSource.FromData(data);
        if (string.Equals(source?.TypeIdentifier, Named(NSPasteboardType.Png), StringComparison.Ordinal)) return Some(consume(data));
        using CGImage? image = source?.CreateImage(0, new CGImageOptions());
        using NSBitmapImageRep? bitmap = image is null ? null : new(image);
        using NSData? encoded = bitmap?.RepresentationUsingTypeProperties(NSBitmapImageFileType.Png);
        return Optional(encoded).Map(consume);
    }

    // --- [WRITING]

    public static Fin<Unit> Copy(DataTransfer transfer)
        => Written(transfer, copied: true, static writers => {
            NSPasteboard board = NSPasteboard.GeneralPasteboard;
            _ = board.ClearContents();
            return Fault.Unless(board.WriteObjects([.. writers]), SkiaReason.Refused, board.Name);
        });

    internal static bool Write(NSPasteboard board, string text) {
        _ = board.ClearContents();
        return board.SetStringForType(text, Named(NSPasteboardType.String));
    }

    internal static Fin<Unit> Written(DataTransfer transfer, bool copied, Func<Seq<INSPasteboardWriting>, Fin<Unit>> consume) {
        Option<string> token = transfer.Lend(copied);
        return Try.lift(Fin<Unit> () => transfer switch {
            null or Seq<FileSystemInfo> { IsEmpty: true } => Fault.Of(SkiaReason.Missing, transfer),
            Seq<FileSystemInfo> files => files.Traverse(static entry => use(() => NSUrl.FromFilename(entry.FullName))).As()
                .Bind(urls => IO.lift(() => consume(urls.Map(static INSPasteboardWriting (url) => url)))).Bracket().RunSafe(),
            CarriedItems => Item(static _ => true),
            string text => Item(item => item.SetStringForType(text, Named(NSPasteboardType.String))),
            Unicolour color => Item(item => Colored(item, color)),
            SKData picture => Item(item => Pictured(item, picture)),
        }).Run();

        Fin<Unit> Item(Func<NSPasteboardItem, bool> fill) {
            using NSPasteboardItem item = new();
            return Fault.Unless(token.ForAll(identity => item.SetStringForType(identity, DataTransfer.Format)) && fill(item), SkiaReason.Refused, transfer).Bind(_ => consume([item]));
        }

        static bool Pictured(NSPasteboardItem item, SKData picture) {
            using NSData data = NSData.FromBytes(picture.Data, (nuint)picture.Size);
            GC.KeepAlive(picture);
            return Png(data, encoded => item.SetDataForType(encoded, Named(NSPasteboardType.Png))).IfNone(noneValue: false);
        }

        static bool Colored(NSPasteboardItem item, Unicolour color) {
            using NSColor native = AppKitAppearance.Tint(color);
            string type = Named(NSPasteboardType.Color);
            using NSObject? encoded = native.GetPasteboardPropertyListForType(type);
            return encoded is { } value && (value is NSData data ? item.SetDataForType(data, type) : item.SetPropertyListForType(value, type))
                && item.SetStringForType(color.ConvertToConfiguration(Configuration.Default).Hex, Named(NSPasteboardType.String));
        }
    }
}
