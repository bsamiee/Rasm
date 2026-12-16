using System.Diagnostics;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Parts;

namespace Rasm.UI.Eto.Input;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register("RasmAppKitTransfer")]
internal sealed class AppKitTransfer : NSObject, INSDraggingSource {

    // --- [STATE]

    private static readonly string s_text = Named(NSPasteboardType.String.GetConstant());
    private static readonly string s_file = Named(NSPasteboardType.FileUrl.GetConstant());
    private static readonly string s_color = Named(NSPasteboardType.Color.GetConstant());
    private static readonly string s_drag = Named(NSPasteboardName.Drag.GetConstant());

    private readonly string _kind = Guid.NewGuid().ToString();
    private HashMap<string, (string Id, Transfer.Keys Keys)> _carried;

    internal AppKitTransfer() { }

    internal AppKitTransfer(NativeHandle handle) : base(handle) { }

    internal string[] Kinds => [_kind, s_file, s_color, s_text];

    private static string Named(NSString? constant) => constant?.ToString() ?? throw new UnreachableException();

    // --- [PASTEBOARD]

    internal Fin<Unit> Written(NSPasteboard board, Transfer transfer)
        => Contents(board.Name, transfer).Bind(writers => {
            ignore(board.ClearContents());
            return Fault.Unless(board.WriteObjects([.. writers]), UIReason.Refused, board.Name);
        });

    internal Option<Transfer> Read(NSPasteboard board) {
        string[] types = board.Types;
        return _carried.Find(board.Name).Filter(held => types.Contains(_kind, StringComparer.Ordinal) && board.GetStringForType(_kind) == held.Id)
                .Map(static Transfer (held) => held.Keys)
            || Some(board).Filter(_ => types.Contains(s_file, StringComparer.Ordinal))
                .Map(static held => toSeq(held.ReadObjectsForClasses([new Class(typeof(NSUrl))], options: null).OfType<NSUrl>())
                    .Filter(static url => url.IsFileUrl).Choose(static url => Optional(url.Path))
                    .Map(static FileSystemInfo (path) => Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path)).Strict())
                .Filter(static files => !files.IsEmpty)
                .Map(static Transfer (files) => new Transfer.Files(files))
            || Some(board).Filter(_ => types.Contains(s_color, StringComparer.Ordinal)).Bind(static held => Optional(NSColor.FromPasteboard(held)))
                .Map(static Transfer (color) => new Transfer.Color(AppKitAppearance.Tone(color)))
            || Optional(board.GetStringForType(s_text)).Map(static Transfer (text) => new Transfer.Text(text));
    }

    private Fin<Seq<INSPasteboardWriting>> Contents(string board, Transfer transfer) {
        _carried = _carried.Remove(board);
        return transfer switch {
            Transfer.Keys keys => Item(_kind, Guid.NewGuid().ToString(), Some(keys)),
            Transfer.Text text => Item(s_text, text.Value, None),
            Transfer.Files { Entries.IsEmpty: true } => Fault.Of(UIReason.Missing, board),
            Transfer.Files files => files.Entries.Map(static INSPasteboardWriting (entry) => NSUrl.FromFilename(entry.FullName)).Strict(),
            Transfer.Color color => Seq<INSPasteboardWriting>(AppKitAppearance.Tint(color.Value)),
        };

        Fin<Seq<INSPasteboardWriting>> Item(string kind, string value, Option<Transfer.Keys> keys) {
            NSPasteboardItem item = new();
            return Fault.Unless(item.SetStringForType(value, kind), UIReason.Refused, kind)
                .MapFail(error => fun(item.Dispose)().Return(error))
                .Map(_ => keys.Iter(held => _carried = _carried.AddOrUpdate(board, (value, held))).Return(Seq<INSPasteboardWriting>(item)));
        }
    }

    // --- [DRAGGING]

    internal Fin<NSDraggingItem[]> Items(PaneChange.Lifted lifted, Option<NSImage> preview) {
        Option<(NSImage Image, CGRect Frame)> picture = from image in preview
                                                      from painting in lifted.Preview
                                                      let bounds = painting.Bounds
                                                      select (image, new CGRect(bounds.Left, bounds.Top, bounds.Width, bounds.Height));
        return Contents(s_drag, lifted.Transfer).Map(writers => writers.Map(writer => {
            NSDraggingItem item = new(writer);
            picture.Match(
                Some: held => item.SetDraggingFrame(held.Frame, held.Image),
                None: () => item.DraggingFrame = new CGRect(lifted.At.X, lifted.At.Y, 1, 1));
            return item;
        }).ToArray());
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
