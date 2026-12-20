using System.Diagnostics;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Eto.Styling;
using Rasm.Skia;
using Rasm.Skia.Hosting;
using Rasm.Skia.Parts;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register]
internal sealed class AppKitTransfer : NSObject, INSDraggingSource {

    // --- [STATE]

    private static readonly Class s_url = new(typeof(NSUrl));

    private static string TextType => Named(NSPasteboardType.String.GetConstant());
    private static string FileType => Named(NSPasteboardType.FileUrl.GetConstant());
    private static string ColorType => Named(NSPasteboardType.Color.GetConstant());
    private HashMap<nint, string> _dragging;
    private Option<(nint Sequence, nint ChangeCount, Option<Transfer> Value)> _dragCache;

    internal AppKitTransfer() { }

    internal AppKitTransfer(NativeHandle handle) : base(handle) { }

    internal static string[] Kinds => [LocalTransfer.Format, FileType, ColorType, TextType];

    private static string Named(NSString? constant) => constant?.ToString() ?? throw new UnreachableException();

    // --- [PASTEBOARD]

    internal static Fin<Unit> Copy(Transfer transfer)
        => LocalTransfer.Copied(transfer, token => WithWriters(transfer, token, writers => {
            NSPasteboard board = NSPasteboard.GeneralPasteboard;
            _ = board.ClearContents();
            return Fault.Unless(board.WriteObjects([.. writers]), SkiaReason.Refused, board.Name);
        }));

    internal Option<Transfer> Read(INSDraggingInfo sender) {
        nint sequence = sender.DraggingSequenceNumber;
        NSPasteboard board = sender.DraggingPasteboard;
        nint count = board.ChangeCount;
        return _dragCache.Filter(held => held.Sequence == sequence && held.ChangeCount == count).Match(
            Some: static held => held.Value,
            None: () => {
                Option<Transfer> resolved = Read(board);
                _dragCache = Some((sequence, count, resolved));
                return resolved;
            });
    }

    internal static Option<Transfer> Read(NSPasteboard board, Func<Option<Transfer>>? otherFiles = null, bool clipboard = false)
        => LocalTransfer.Resolve(Optional(board.GetStringForType(LocalTransfer.Format)), clipboard)
            || ReadFiles(board)
            || (otherFiles?.Invoke() ?? None)
            || ReadColor(board)
            || Optional(board.GetStringForType(TextType)).Map(static Transfer (text) => new Transfer.Text(text));

    internal void ClearDragCache() => _dragCache = None;

    private static Option<Transfer> ReadFiles(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([FileType]) is null) return None;
        NSObject[]? items = board.ReadObjectsForClasses([s_url], options: null);
        if (items is null) return None;
        try {
            return EtoTransfer.Files(toSeq(items.OfType<NSUrl>())
                .Filter(static url => url.IsFileUrl)
                .Choose(static url => Optional(url.FilePathUrl?.Path ?? url.Path)));
        } finally {
            toSeq(items).Iter(static item => item.Dispose());
        }
    }

    private static Option<Transfer> ReadColor(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([ColorType]) is null) return None;
        using NSColor? color = NSColor.FromPasteboard(board);
        return Optional(color).Bind(AppKitAppearance.Tone).Map(static Transfer (tone) => new Transfer.Color(tone));
    }

    private static Fin<T> WithWriters<T>(Transfer transfer, Option<string> token, Func<Seq<INSPasteboardWriting>, Fin<T>> consume) {
        return transfer switch {
            Transfer.Keys => WithItem(static _ => true),
            Transfer.Text text => WithItem(item => item.SetStringForType(text.Value, TextType)),
            Transfer.Files { Entries.IsEmpty: true } => Fault.Of(SkiaReason.Missing, transfer),
            Transfer.Files files => Owned(files.Entries.Map(static entry => new Func<NSUrl>(() => NSUrl.FromFilename(entry.FullName))),
                urls => consume(urls.Map(static INSPasteboardWriting (url) => url))),
            Transfer.Color color => WithItem(item => ColorItem(item, color.Value)),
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

    private static Fin<T> Owned<TItem, T>(Seq<Func<TItem>> made, Func<Seq<TItem>, Fin<T>> consume) where TItem : NSObject {
        Seq<Fin<TItem>> held = made.Map(static make => Try.lift(make).Run()).Strict();
        try {
            return held.Traverse(static item => item).As().Bind(items => Try.lift(Fin<T> () => consume(items)).Run());
        } finally {
            held.Iter(static item => item.Iter(static owned => owned.Dispose()));
        }
    }

    // --- [DRAGGING]

    internal Fin<Unit> Begun(NSView pane, NSEvent dragged, PaneChange.Lifted lifted, Option<NSImage> preview) {
        Option<(NSImage Image, CGRect Frame)> picture = from image in preview
                                                        from painting in lifted.Preview
                                                        let bounds = painting.Bounds
                                                        let width = Math.Max(1d, bounds.Width)
                                                        let height = Math.Max(1d, bounds.Height)
                                                        select (image, new CGRect(bounds.Left, bounds.Top, width, height));
        Option<string> token = LocalTransfer.Carry(lifted.Transfer);
        return Try.lift(Fin<Unit> () => WithWriters(lifted.Transfer, token, writers =>
                Owned(toSeq(writers.Index()).Map(held => new Func<NSDraggingItem>(() => DragItem(
                    held.Item, held.Index is 0 ? picture : None, lifted.At))),
                    items => Optional(pane.BeginDraggingSession([.. items], dragged, this)).ToFin(Fault.Of(SkiaReason.Refused, lifted.Pane))
                        .Map(session => {
                            token.Iter(identity => _dragging = _dragging.Add(session.DraggingSequenceNumber, identity));
                            return unit;
                        }))))
            .Run().MapFail(error => {
                token.Iter(LocalTransfer.Released);
                return error;
            });
    }

    private static NSDraggingItem DragItem(INSPasteboardWriting writer, Option<(NSImage Image, CGRect Frame)> picture, SKPoint at) {
        NSDraggingItem item = new(writer);
        picture.Match(
            Some: held => {
                held.Image.Size = held.Frame.Size;
                item.SetDraggingFrame(held.Frame, held.Image);
            },
            None: () => item.DraggingFrame = new CGRect(at.X, at.Y, 1, 1));
        return item;
    }

    [Export("draggingSession:sourceOperationMaskForDraggingContext:")]
    public NSDragOperation Masked(NSDraggingSession session, NSDraggingContext context)
        => context switch {
            NSDraggingContext.WithinApplication => NSDragOperation.Copy | NSDragOperation.Move,
            NSDraggingContext.OutsideApplication => LocalTransfer.Resolve(_dragging.Find(session.DraggingSequenceNumber)
                    || Optional(session.DraggingPasteboard.GetStringForType(LocalTransfer.Format)))
                .Exists(static transfer => transfer is Transfer.Keys) ? NSDragOperation.None : NSDragOperation.Copy,
        };

    [Export("draggingSession:endedAtPoint:operation:")]
    public void Ended(NSDraggingSession session, CGPoint _, NSDragOperation _1) {
        nint sequence = session.DraggingSequenceNumber;
        _dragging.Find(sequence).Iter(LocalTransfer.Released);
        _dragging = _dragging.Remove(sequence);
        _dragCache = _dragCache.Filter(held => held.Sequence != sequence);
    }

    protected override void Dispose(bool disposing) {
        if (disposing) {
            _dragging.Iter(static (_, token) => LocalTransfer.Released(token));
            _dragging = [];
            _dragCache = None;
        }

        base.Dispose(disposing);
    }
}
