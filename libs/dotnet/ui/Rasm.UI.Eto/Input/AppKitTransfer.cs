using System.Diagnostics;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Parts;
using SkiaSharp;

namespace Rasm.UI.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitTransfer : NSObject, INSDraggingSource {

    // --- [STATE]

    private readonly string _text = Named(NSPasteboardType.String.GetConstant());
    private readonly string _file = Named(NSPasteboardType.FileUrl.GetConstant());
    private readonly string _color = Named(NSPasteboardType.Color.GetConstant());
    private static readonly Class s_url = new(typeof(NSUrl));

    private readonly string _kind = Guid.NewGuid().ToString();
    private HashMap<string, (string Id, Transfer.Keys Keys)> _carried;

    internal AppKitTransfer() { }

    internal AppKitTransfer(NativeHandle handle) : base(handle) { }

    internal string[] Kinds => [_kind, _file, _color, _text];

    private static string Named(NSString? constant) => constant?.ToString() ?? throw new UnreachableException();

    // --- [PASTEBOARD]

    internal Fin<Unit> Written(NSPasteboard board, Transfer transfer)
        => WithWriters(board.Name, transfer, writers => {
            ignore(board.ClearContents());
            return Fault.Unless(board.WriteObjects([.. writers]), UIReason.Refused, board.Name);
        });

    internal Option<Transfer> Read(NSPasteboard board)
        => _carried.Find(board.Name).Filter(held => string.Equals(board.GetStringForType(_kind), held.Id, StringComparison.Ordinal))
                .Map(static Transfer (held) => held.Keys)
            || Some(board).Filter(held => held.GetAvailableTypeFromArray([_file]) is not null)
                .Map(static held => toSeq(Optional(held.ReadObjectsForClasses([s_url], options: null)).IfNone([]).OfType<NSUrl>())
                    .Filter(static url => url.IsFileUrl).Choose(static url => Optional(url.Path))
                    .Map(static FileSystemInfo (path) => Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path)).Strict())
                .Filter(static files => !files.IsEmpty)
                .Map(static Transfer (files) => new Transfer.Files(files))
            || Some(board).Filter(held => held.GetAvailableTypeFromArray([_color]) is not null).Bind(static held => Optional(NSColor.FromPasteboard(held)))
                .Map(static Transfer (color) => new Transfer.Color(AppKitAppearance.Tone(color)))
            || Optional(board.GetStringForType(_text)).Map(static Transfer (text) => new Transfer.Text(text));

    private Fin<T> WithWriters<T>(string board, Transfer transfer, Func<Seq<INSPasteboardWriting>, Fin<T>> consume) {
        _carried = _carried.Remove(board);
        return transfer switch {
            Transfer.Keys keys => WithItem(board, _kind, Guid.NewGuid().ToString(), Some(keys), consume),
            Transfer.Text text => WithItem(board, _text, text.Value, None, consume),
            Transfer.Files { Entries.IsEmpty: true } => Fault.Of(UIReason.Missing, board),
            Transfer.Files files => Owned(files.Entries.Map(static entry => new Func<NSUrl>(() => NSUrl.FromFilename(entry.FullName))),
                urls => consume(urls.Map(static INSPasteboardWriting (url) => url))),
            Transfer.Color color => Owned<NSColor, T>([() => AppKitAppearance.Tint(color.Value)], colors => consume(colors.Map(static INSPasteboardWriting (tint) => tint))),
        };
    }

    private Fin<T> WithItem<T>(string board, string kind, string value, Option<Transfer.Keys> keys, Func<Seq<INSPasteboardWriting>, Fin<T>> consume)
        => Owned<NSPasteboardItem, T>([static () => new()], items => Fault.Unless(items.ForAll(item => item.SetStringForType(value, kind)), UIReason.Refused, kind).Bind(_ => {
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
                                                        select (image, new CGRect(bounds.Left, bounds.Top, bounds.Width, bounds.Height));
        return WithWriters(Named(NSPasteboardName.Drag.GetConstant()), lifted.Transfer, writers =>
            Owned(writers.Map(writer => new Func<NSDraggingItem>(() => DragItem(writer, picture, lifted.At))),
            items => Optional(pane.BeginDraggingSession([.. items], dragged, this)).ToFin(Fault.Of(UIReason.Refused, lifted.Pane)).Map(static _ => unit)));
    }

    private static NSDraggingItem DragItem(INSPasteboardWriting writer, Option<(NSImage Image, CGRect Frame)> picture, SKPoint at) {
        NSDraggingItem item = new(writer);
        picture.Match(
            Some: held => item.SetDraggingFrame(held.Frame, held.Image),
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
    public void Ended(NSDraggingSession session, CGPoint _, NSDragOperation _1) => _carried = _carried.Remove(session.DraggingPasteboard.Name);
}
