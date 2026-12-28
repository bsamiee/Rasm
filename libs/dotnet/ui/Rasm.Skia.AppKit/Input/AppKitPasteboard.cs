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

namespace Rasm.Skia.AppKit.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitDragging : NSObject, INSDraggingSource {
    private HashMap<nint, (Option<string> Token, Option<Func<EditPhase, IO<bool>>> Outside)> _carried;
    private Option<(nint Sequence, nint ChangeCount, Option<DataTransfer> Value)> _read;

    internal AppKitDragging() { }

    internal AppKitDragging(NativeHandle handle) : base(handle) { }

    // --- [DESTINATION]

    internal Option<DataTransfer> Read(INSDraggingInfo sender) {
        nint sequence = sender.DraggingSequenceNumber;
        NSPasteboard board = sender.DraggingPasteboard;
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
        Option<string> token = LocalTransfer.Carry(request.Transfer);
        return Try.lift(Fin<Unit> () => AppKitPasteboard.WithWriters(request.Transfer, token, writers =>
                AppKitPasteboard.Owned(toSeq(writers.Index()).Map(held => new Func<NSDraggingItem>(() => Item(held.Item, preview.Filter(_ => held.Index is 0), request.At))),
                    items => Optional(source.BeginDraggingSession([.. items], dragged, this)).ToFin(Fault.Of(SkiaReason.Refused, request.Pane))
                        .Map(session => ignore(_carried = _carried.Add(session.DraggingSequenceNumber, (token, request.Outside)))))))
            .Run().MapFail(error => token.Iter(LocalTransfer.Released).Return(error));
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
            NSDraggingContext.OutsideApplication => LocalTransfer.Resolve(_carried.Find(session.DraggingSequenceNumber).Bind(static held => held.Token)
                    || Optional(session.DraggingPasteboard.GetStringForType(LocalTransfer.Format)))
                .Exists(static transfer => transfer is DataTransfer.Keys) ? NSDragOperation.None : NSDragOperation.Copy,
        };

    [Export("draggingSession:movedToPoint:")]
    public void Moved(NSDraggingSession session, CGPoint _)
        => _carried.Find(session.DraggingSequenceNumber).Bind(static held => held.Outside).Iter(outside =>
            session.AnimatesToStartingPositionsOnCancelOrFail = !Followed(outside, EditPhase.Step));

    private static bool Followed(Func<EditPhase, IO<bool>> outside, EditPhase phase)
        => MainThread.Observed(outside(phase).RunSafe(), nameof(HostRequest.Drag.Outside), None).IfFail(alternative: false);

    [Export("draggingSession:endedAtPoint:operation:")]
    public void Ended(NSDraggingSession session, CGPoint _, NSDragOperation operation) {
        nint sequence = session.DraggingSequenceNumber;
        Option<(Option<string> Token, Option<Func<EditPhase, IO<bool>>> Outside)> ended = _carried.Find(sequence);
        _carried = _carried.Remove(sequence);
        ended.Bind(static held => held.Token).Iter(LocalTransfer.Released);
        ended.Bind(static held => held.Outside).Iter(outside =>
            ignore(Followed(outside, operation is NSDragOperation.None && NSEvent.CurrentPressedMouseButtons is 0u ? EditPhase.Commit : EditPhase.Cancel)));
        _read = _read.Filter(held => held.Sequence != sequence);
    }

    protected override void Dispose(bool disposing) {
        if (disposing) {
            _carried.Iter(static (_, held) => held.Token.Iter(LocalTransfer.Released));
            (_carried, _read) = ([], None);
        }

        base.Dispose(disposing);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppKitPasteboard {
    private static readonly Class s_url = new(typeof(NSUrl));

    private static string TextType => Named(NSPasteboardType.String.GetConstant());
    private static string FileType => Named(NSPasteboardType.FileUrl.GetConstant());
    private static string ColorType => Named(NSPasteboardType.Color.GetConstant());

    internal static string[] Kinds => [LocalTransfer.Format, FileType, ColorType, TextType];

    internal static bool IsText(string kind) => string.Equals(kind, TextType, StringComparison.Ordinal);

    private static string Named(NSString? constant) => constant?.ToString() ?? throw new UnreachableException();

    // --- [READING]

    public static Option<DataTransfer> Read(NSPasteboard board, bool clipboard = false)
        => LocalTransfer.Resolve(Optional(board.GetStringForType(LocalTransfer.Format)), clipboard)
            || ReadFiles(board)
            || ReadColor(board)
            || Written(board).Map(static DataTransfer (text) => new DataTransfer.Text(text));

    internal static Option<string> Written(NSPasteboard board) => Optional(board.GetStringForType(TextType));

    private static Option<DataTransfer> ReadFiles(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([FileType]) is null) return None;
        Seq<NSObject> items = toSeq(board.ReadObjectsForClasses([s_url], options: null)).Strict();
        try {
            return LocalTransfer.Files(items.Choose(static item => Optional(item as NSUrl))
                .Filter(static url => url.IsFileUrl)
                .Choose(static url => Optional(url.FilePathUrl?.Path ?? url.Path)));
        } finally {
            items.Iter(static item => item.Dispose());
        }
    }

    private static Option<DataTransfer> ReadColor(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([ColorType]) is null) return None;
        using NSColor? color = NSColor.FromPasteboard(board);
        return Optional(color).Bind(AppKitAppearance.Tone).Map(static DataTransfer (tone) => new DataTransfer.Color(tone));
    }

    // --- [WRITING]

    public static Fin<Unit> Copy(DataTransfer transfer)
        => LocalTransfer.Copied(transfer, token => WithWriters(transfer, token, static writers => {
            NSPasteboard board = NSPasteboard.GeneralPasteboard;
            _ = board.ClearContents();
            return Fault.Unless(board.WriteObjects([.. writers]), SkiaReason.Refused, board.Name);
        }));

    internal static bool Write(NSPasteboard board, string text) {
        _ = board.ClearContents();
        return board.SetStringForType(text, TextType);
    }

    internal static Fin<T> WithWriters<T>(DataTransfer transfer, Option<string> token, Func<Seq<INSPasteboardWriting>, Fin<T>> consume) {
        return transfer switch {
            DataTransfer.Keys => WithItem(static _ => true),
            DataTransfer.Text text => WithItem(item => item.SetStringForType(text.Value, TextType)),
            DataTransfer.Files { Entries.IsEmpty: true } => Fault.Of(SkiaReason.Missing, transfer),
            DataTransfer.Files files => Owned(files.Entries.Map(static entry => new Func<NSUrl>(() => NSUrl.FromFilename(entry.FullName))),
                urls => consume(urls.Map(static INSPasteboardWriting (url) => url))),
            DataTransfer.Color color => WithItem(item => ColorItem(item, color.Value)),
        };

        Fin<T> WithItem(Func<NSPasteboardItem, bool> fill) {
            using NSPasteboardItem item = new();
            return Fault.Unless(token.ForAll(identity => item.SetStringForType(identity, LocalTransfer.Format)) && fill(item), SkiaReason.Refused, transfer)
                .Bind(_ => consume([item]));
        }

        static bool ColorItem(NSPasteboardItem item, Unicolour color) {
            using NSColor native = AppKitAppearance.Tint(color);
            using NSObject? encoded = native.GetPasteboardPropertyListForType(ColorType);
            return encoded is { } value && (value is NSData data ? item.SetDataForType(data, ColorType) : item.SetPropertyListForType(value, ColorType))
                && item.SetStringForType(color.ConvertToConfiguration(Configuration.Default).Hex, TextType);
        }
    }

    internal static Fin<T> Owned<TItem, T>(Seq<Func<TItem>> made, Func<Seq<TItem>, Fin<T>> consume) where TItem : NSObject {
        Seq<Fin<TItem>> held = made.Map(static make => Try.lift(make).Run()).Strict();
        try {
            return held.Traverse(static item => item).As().Bind(items => Try.lift(Fin<T> () => consume(items)).Run());
        } finally {
            held.Iter(static item => item.Iter(static owned => owned.Dispose()));
        }
    }
}
