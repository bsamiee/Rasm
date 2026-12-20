using System.Diagnostics;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Presentation.Eto.Styling;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Parts;
using SkiaSharp;

namespace Rasm.Presentation.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitTransfer : NSObject, INSDraggingSource {

    // --- [STATE]

    private static readonly Class s_url = new(typeof(NSUrl));

    private readonly string _text = Named(NSPasteboardType.String.GetConstant());
    private readonly string _file = Named(NSPasteboardType.FileUrl.GetConstant());
    private readonly string _color = Named(NSPasteboardType.Color.GetConstant());
    private readonly string _kind = Guid.NewGuid().ToString();
    private HashMap<string, (string Id, Transfer.Keys Keys)> _carried;
    private HashMap<string, (nint ChangeCount, Option<Transfer> Value)> _boardCache;
    private Option<(nint Sequence, Option<Transfer> Value)> _dragCache;

    internal AppKitTransfer() { }

    internal AppKitTransfer(NativeHandle handle) : base(handle) { }

    internal string[] Kinds => [_kind, _file, _color, _text];

    private static string Named(NSString? constant) => constant?.ToString() ?? throw new UnreachableException();

    // --- [PASTEBOARD]

    internal Fin<Unit> Written(NSPasteboard board, Transfer transfer) {
        _boardCache = _boardCache.Remove(board.Name);
        return WithWriters(board.Name, transfer, writers => {
            ignore(board.ClearContents());
            Fin<Unit> wrote = Fault.Unless(board.WriteObjects([.. writers]), PresentationReason.Refused, board.Name);
            _boardCache = wrote.IsSucc ? _boardCache.AddOrUpdate(board.Name, (board.ChangeCount, Some(transfer))) : _boardCache.Remove(board.Name);
            return wrote;
        });
    }

    internal Option<Transfer> Read(INSDraggingInfo sender) {
        nint sequence = sender.DraggingSequenceNumber;
        return _dragCache.Filter(held => held.Sequence == sequence).Match(
            Some: static held => held.Value,
            None: () => {
                Option<Transfer> resolved = Read(sender.DraggingPasteboard);
                _dragCache = Some((sequence, resolved));
                return resolved;
            });
    }

    internal Option<Transfer> Read(NSPasteboard board) {
        string name = board.Name;
        nint count = board.ChangeCount;
        return _boardCache.Find(name).Filter(held => held.ChangeCount == count).Match(
            Some: static held => held.Value,
            None: () => {
                Option<Transfer> resolved = Decoded(board);
                _boardCache = _boardCache.AddOrUpdate(name, (count, resolved));
                return resolved;
            });
    }

    internal Unit ClearDragCache() {
        _dragCache = None;
        return unit;
    }

    private Option<Transfer> Decoded(NSPasteboard board)
        => _carried.Find(board.Name).Filter(held => string.Equals(board.GetStringForType(_kind), held.Id, StringComparison.Ordinal))
                .Map(static Transfer (held) => held.Keys)
            || ReadFiles(board)
            || ReadColor(board)
            || Optional(board.GetStringForType(_text)).Map(static Transfer (text) => new Transfer.Text(text));

    private Option<Transfer> ReadFiles(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([_file]) is null) return None;
        NSObject[]? items = board.ReadObjectsForClasses([s_url], options: null);
        if (items is null || items.Length is 0) return None;
        try {
            Seq<FileSystemInfo> files = toSeq(items.OfType<NSUrl>())
                .Filter(static url => url.IsFileUrl)
                .Choose(static url => Optional(url.Path).Filter(static path => path.Length > 0))
                .Map(static FileSystemInfo (path) => Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path))
                .Strict();
            return files.IsEmpty ? None : Some<Transfer>(new Transfer.Files(files));
        } finally {
            toSeq(items).Iter(static item => item.Dispose());
        }
    }

    private Option<Transfer> ReadColor(NSPasteboard board) {
        if (board.GetAvailableTypeFromArray([_color]) is null) return None;
        using NSColor? color = NSColor.FromPasteboard(board);
        return Optional(color).Bind(AppKitAppearance.Tone).Map(static Transfer (tone) => new Transfer.Color(tone));
    }

    private Fin<T> WithWriters<T>(string board, Transfer transfer, Func<Seq<INSPasteboardWriting>, Fin<T>> consume) {
        _carried = _carried.Remove(board);
        return transfer switch {
            Transfer.Keys keys => WithItem(board, _kind, Guid.NewGuid().ToString(), Some(keys), consume),
            Transfer.Text text => WithItem(board, _text, text.Value, None, consume),
            Transfer.Files { Entries.IsEmpty: true } => Fault.Of(PresentationReason.Missing, board),
            Transfer.Files files => Owned(files.Entries.Map(static entry => new Func<NSUrl>(() => NSUrl.FromFilename(entry.FullName))),
                urls => consume(urls.Map(static INSPasteboardWriting (url) => url))),
            Transfer.Color color => Owned([() => AppKitAppearance.Tint(color.Value)], colors => consume(colors.Map(static INSPasteboardWriting (tint) => tint))),
        };
    }

    private Fin<T> WithItem<T>(string board, string kind, string value, Option<Transfer.Keys> keys, Func<Seq<INSPasteboardWriting>, Fin<T>> consume)
        => Owned<NSPasteboardItem, T>([static () => new()], items => Fault.Unless(items.ForAll(item => item.SetStringForType(value, kind)), PresentationReason.Refused, kind).Bind(_ => {
            keys.Iter(held => _carried = _carried.AddOrUpdate(board, (value, held)));
            return consume(items.Map(static INSPasteboardWriting (item) => item));
        })).MapFail(error => ignore(_carried = _carried.Remove(board)).Return(error));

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
        string dragBoard = Named(NSPasteboardName.Drag.GetConstant());
        _boardCache = _boardCache.Remove(dragBoard);
        _dragCache = None;
        return WithWriters(dragBoard, lifted.Transfer, writers =>
            Owned(writers.Map(writer => new Func<NSDraggingItem>(() => DragItem(writer, picture, lifted.At))),
                items => Optional(pane.BeginDraggingSession([.. items], dragged, this)).ToFin(Fault.Of(PresentationReason.Refused, lifted.Pane)).Map(static _ => unit)));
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
        => (context, _carried.ContainsKey(session.DraggingPasteboard.Name)) switch {
            (NSDraggingContext.WithinApplication, _) => NSDragOperation.Copy | NSDragOperation.Move | NSDragOperation.Generic,
            (NSDraggingContext.OutsideApplication, true) => NSDragOperation.None,
            (NSDraggingContext.OutsideApplication, false) => NSDragOperation.Copy,
        };

    [Export("draggingSession:endedAtPoint:operation:")]
    public void Ended(NSDraggingSession session, CGPoint _, NSDragOperation _1) {
        string name = session.DraggingPasteboard.Name;
        _carried = _carried.Remove(name);
        _boardCache = _boardCache.Remove(name);
        _dragCache = None;
    }

    protected override void Dispose(bool disposing) {
        if (disposing) {
            _carried = [];
            _boardCache = [];
            _dragCache = None;
        }

        base.Dispose(disposing);
    }
}
