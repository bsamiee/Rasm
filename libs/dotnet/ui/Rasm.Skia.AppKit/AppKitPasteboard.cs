using System.Diagnostics;
using AppKit;
using CoreGraphics;
using Foundation;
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

    // --- [DESTINATION]

    internal Option<DataTransfer> Read(INSDraggingInfo sender) => Read(sender.DraggingSequenceNumber, sender.DraggingPasteboard);

    private Option<DataTransfer> Read(nint sequence, NSPasteboard board) {
        nint count = board.ChangeCount;
        return _read.Filter(held => held.Sequence == sequence && held.ChangeCount == count).Match(
            Some: static held => held.Value,
            None: () => {
                Option<DataTransfer> resolved = AppKitPasteboard.Read(board);
                _read = Some((sequence, count, resolved));
                return resolved;
            });
    }

    internal void Finished() => _read = None;

    // --- [SOURCE]

    internal Fin<Unit> Begun(NSView source, NSEvent dragged, HostRequest.Drag request, Option<NSImage> preview) {
        using NSImage? image = preview.ValueUnsafe();
        return AppKitPasteboard.Written(request.Transfer, copied: false, writers => {
            Seq<NSDraggingItem> items = toSeq(writers.Index()).Map(held => Item(held.Item, preview.Filter(_ => held.Index is 0), request.At)).Strict();
            try {
                return Optional(source.BeginDraggingSession([.. items], dragged, this)).ToFin(Fault.Of(SkiaReason.Refused, request.Pane))
                    .Map(session => request.Outside.Iter(outside => _followed = _followed.Add(session.DraggingSequenceNumber, outside)));
            } finally {
                items.Iter(static item => item.Dispose());
            }
        });
    }

    private static NSDraggingItem Item(INSPasteboardWriting writer, Option<NSImage> picture, SKPoint at) {
        NSDraggingItem item = new(writer);
        picture.Match(
            Some: image => item.SetDraggingFrame(new CGRect(at.X - image.Size.Width / 2, at.Y - image.Size.Height / 2, image.Size.Width, image.Size.Height), image),
            None: () => item.DraggingFrame = new CGRect(at.X, at.Y, 1, 1));
        return item;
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

    private static bool Followed(Func<EditPhase, IO<bool>> outside, EditPhase phase)
        => HostFaults.Observed(outside(phase).RunSafe(), nameof(HostRequest.Drag.Outside), None).IfFail(alternative: false);

    [Export("draggingSession:endedAtPoint:operation:")]
    public void Ended(NSDraggingSession session, CGPoint _, NSDragOperation operation) {
        nint sequence = session.DraggingSequenceNumber;
        Option<Func<EditPhase, IO<bool>>> ended = _followed.Find(sequence);
        _followed = _followed.Remove(sequence);
        ended.Iter(outside =>
            ignore(Followed(outside, operation is NSDragOperation.None && NSEvent.CurrentPressedMouseButtons is 0u ? EditPhase.Commit : EditPhase.Cancel)));
        _read = _read.Filter(held => held.Sequence != sequence);
    }

    protected override void Dispose(bool disposing) {
        if (disposing) (_followed, _read) = ([], None);
        base.Dispose(disposing);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppKitPasteboard {
    private static readonly Class s_url = new(typeof(NSUrl));

    private static string TextType { get; } = Named(NSPasteboardType.String.GetConstant());
    private static string FileType { get; } = Named(NSPasteboardType.FileUrl.GetConstant());
    private static string ColorType { get; } = Named(NSPasteboardType.Color.GetConstant());

    private static string PngType { get; } = Named(NSPasteboardType.Png.GetConstant());
    private static string TiffType { get; } = Named(NSPasteboardType.Tiff.GetConstant());

    internal static string[] Kinds => [DataTransfer.Format, FileType, ColorType, TextType, PngType, TiffType];

    internal static bool IsText(string kind) => string.Equals(kind, TextType, StringComparison.Ordinal);

    private static string Named(NSString? constant) => constant?.ToString() ?? throw new UnreachableException();

    // --- [READING]

    public static Option<DataTransfer> Read(NSPasteboard board)
        => DataTransfer.Read(Optional(board.GetStringForType(DataTransfer.Format)))
            || ReadFiles(board)
            || ReadColor(board)
            || DataTransfer.Read(Text(board), () => ReadPicture(board));

    internal static Option<string> Text(NSPasteboard board) => Optional(board.GetStringForType(TextType));

    private static Option<DataTransfer> ReadFiles(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([FileType]) is null) return None;
        Seq<NSObject> items = toSeq(board.ReadObjectsForClasses([s_url], options: null)).Strict();
        try {
            return DataTransfer.Files(items.Choose(static item => Optional(item as NSUrl))
                .Filter(static url => url.IsFileUrl)
                .Choose(static url => Optional(url.FilePathUrl?.Path ?? url.Path)));
        } finally {
            items.Iter(static item => item.Dispose());
        }
    }

    private static Option<DataTransfer> ReadColor(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([ColorType]) is null) return None;
        using NSColor? color = NSColor.FromPasteboard(board);
        return Optional(color).Bind(AppKitAppearance.Tone).Map(static DataTransfer (tone) => tone);
    }

    private static Option<SKData> ReadPicture(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([PngType, TiffType]) is not { } type) return None;
        using NSData? data = board.GetDataForType(type);
        using NSBitmapImageRep? bitmap = data is null || string.Equals(type, PngType, StringComparison.Ordinal) ? null : new(data);
        using NSData? encoded = bitmap?.RepresentationUsingTypeProperties(NSBitmapImageFileType.Png);
        return Optional(encoded ?? data).Map(static held => SKData.CreateCopy(held.Bytes, (ulong)held.Length));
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
        return board.SetStringForType(text, TextType);
    }

    internal static Fin<Unit> Written(DataTransfer transfer, bool copied, Func<Seq<INSPasteboardWriting>, Fin<Unit>> consume) {
        Option<string> token = transfer.Lend(copied);
        return Try.lift(Fin<Unit> () => transfer switch {
            null or Seq<FileSystemInfo> { IsEmpty: true } => Fault.Of(SkiaReason.Missing, transfer),
            Seq<FileSystemInfo> files => Consumed(files.Map(static entry => NSUrl.FromFilename(entry.FullName)).Strict()),
            CarriedItems => Item(static _ => true),
            string text => Item(item => item.SetStringForType(text, TextType)),
            Unicolour color => Item(item => Colored(item, color)),
            SKData picture => Item(item => Pictured(item, picture)),
        }).Run();

        Fin<Unit> Item(Func<NSPasteboardItem, bool> fill) {
            using NSPasteboardItem item = new();
            return Fault.Unless(token.ForAll(identity => item.SetStringForType(identity, DataTransfer.Format)) && fill(item), SkiaReason.Refused, transfer).Bind(_ => consume([item]));
        }

        Fin<Unit> Consumed(Seq<NSUrl> urls) {
            try {
                return consume(urls.Map(static INSPasteboardWriting (url) => url));
            } finally {
                urls.Iter(static url => url.Dispose());
            }
        }

        static bool Pictured(NSPasteboardItem item, SKData picture) {
            using NSData data = NSData.FromBytes(picture.Data, (nuint)picture.Size);
            GC.KeepAlive(picture);
            return item.SetDataForType(data, PngType);
        }

        static bool Colored(NSPasteboardItem item, Unicolour color) {
            using NSColor native = AppKitAppearance.Tint(color);
            using NSObject? encoded = native.GetPasteboardPropertyListForType(ColorType);
            return encoded is { } value && (value is NSData data ? item.SetDataForType(data, ColorType) : item.SetPropertyListForType(value, ColorType))
                && item.SetStringForType(color.ConvertToConfiguration(Configuration.Default).Hex, TextType);
        }
    }
}
