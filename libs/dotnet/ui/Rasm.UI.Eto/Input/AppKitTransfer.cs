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

    private readonly string _kind = Guid.NewGuid().ToString();
    private readonly string _text = Named(NSPasteboardType.String.GetConstant());
    private readonly string _file = Named(NSPasteboardType.FileUrl.GetConstant());
    private readonly string _color = Named(NSPasteboardType.Color.GetConstant());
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

    internal Option<Transfer> Read(NSPasteboard board) {
        string[] types = board.Types;
        return _carried.Find(board.Name).Filter(held => types.Contains(_kind, StringComparer.Ordinal) && string.Equals(board.GetStringForType(_kind), held.Id, StringComparison.Ordinal))
                .Map(static Transfer (held) => held.Keys)
            || Some(board).Filter(_ => types.Contains(_file, StringComparer.Ordinal))
                .Map(static held => toSeq(held.ReadObjectsForClasses([new Class(typeof(NSUrl))], options: null).OfType<NSUrl>())
                    .Filter(static url => url.IsFileUrl).Choose(static url => Optional(url.Path))
                    .Map(static FileSystemInfo (path) => Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path)).Strict())
                .Filter(static files => !files.IsEmpty)
                .Map(static Transfer (files) => new Transfer.Files(files))
            || Some(board).Filter(_ => types.Contains(_color, StringComparer.Ordinal)).Bind(static held => Optional(NSColor.FromPasteboard(held)))
                .Map(static Transfer (color) => new Transfer.Color(AppKitAppearance.Tone(color)))
            || Optional(board.GetStringForType(_text)).Map(static Transfer (text) => new Transfer.Text(text));
    }

    private Fin<T> WithWriters<T>(string board, Transfer transfer, Func<Seq<INSPasteboardWriting>, Fin<T>> consume) {
        _carried = _carried.Remove(board);
        return transfer switch {
            Transfer.Keys keys => WithItem(board, _kind, Guid.NewGuid().ToString(), Some(keys), consume),
            Transfer.Text text => WithItem(board, _text, text.Value, None, consume),
            Transfer.Files { Entries.IsEmpty: true } => Fault.Of(UIReason.Missing, board),
            Transfer.Files files => consume(files.Entries.Map(static INSPasteboardWriting (entry) => NSUrl.FromFilename(entry.FullName)).Strict()),
            Transfer.Color color => consume([AppKitAppearance.Tint(color.Value)]),
        };
    }

    private Fin<T> WithItem<T>(string board, string kind, string value, Option<Transfer.Keys> keys, Func<Seq<INSPasteboardWriting>, Fin<T>> consume) {
        using NSPasteboardItem item = new();
        return Fault.Unless(item.SetStringForType(value, kind), UIReason.Refused, kind).Bind(_ => {
            keys.Iter(held => _carried = _carried.AddOrUpdate(board, (value, held)));
            return consume([item]).MapFail(error => ignore(_carried = _carried.Remove(board)).Return(error));
        });
    }

    // --- [DRAGGING]

    internal Fin<Unit> Begun(NSView pane, NSEvent dragged, PaneChange.Lifted lifted, Option<NSImage> preview) {
        Option<(NSImage Image, CGRect Frame)> picture = from image in preview
                                                        from painting in lifted.Preview
                                                        let bounds = painting.Bounds
                                                        select (image, new CGRect(bounds.Left, bounds.Top, bounds.Width, bounds.Height));
        return WithWriters(Named(NSPasteboardName.Drag.GetConstant()), lifted.Transfer, writers => {
            Seq<NSDraggingItem> items = writers.Map(writer => DragItem(writer, picture, lifted.At)).Strict();
            try {
                return Optional(pane.BeginDraggingSession([.. items], dragged, this)).ToFin(Fault.Of(UIReason.Refused, lifted.Pane)).Map(static _ => unit);
            } finally {
                items.Iter(static item => item.Dispose());
            }
        });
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
