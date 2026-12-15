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

    private readonly string _kind = new NSUuid().AsString();
    private HashMap<string, Transfer> _carried;

    internal AppKitTransfer() { }

    internal AppKitTransfer(NativeHandle handle) : base(handle) { }

    internal string[] Kinds => [_kind, s_text, s_file, s_color];

    private static string Named(NSString? constant) => constant?.ToString() ?? throw new UnreachableException();

    // --- [PASTEBOARD]

    internal Unit Written(NSPasteboard board, Transfer transfer) {
        (Seq<(string Kind, string Value)> strings, Seq<INSPasteboardWriting> objects) = Contents(board.Name, transfer);
        ignore(board.ClearContents());
        strings.Iter(row => ignore(board.SetStringForType(row.Value, row.Kind)));
        return ignore(board.WriteObjects([.. objects]));
    }

    internal Option<Transfer> Read(NSPasteboard board)
        => Seq<(string Kind, Func<NSPasteboard, Option<Transfer>> Decoded)>(
                (_kind, held => _carried.Find(held.Name)),
                (s_file, static held => new Transfer.Files(toSeq(held.ReadObjectsForClasses([new Class(typeof(NSUrl))], options: null)).Choose(static read => Optional(read as NSUrl))
                    .Filter(static url => url.IsFileUrl).Choose(static url => Optional(url.Path))
                    .Map(static FileSystemInfo (path) => Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path)).Strict())),
                (s_color, static held => Optional(NSColor.FromPasteboard(held)).Map(static Transfer (color) => new Transfer.Color(AppKitAppearance.Tone(color)))),
                (s_text, static held => Optional(held.GetStringForType(s_text)).Map(static Transfer (text) => new Transfer.Text(text))))
            .Find(row => board.Types.Contains(row.Kind, StringComparer.Ordinal))
            .Bind(row => row.Decoded(board));

    private (Seq<(string Kind, string Value)> Strings, Seq<INSPasteboardWriting> Objects) Contents(string board, Transfer transfer) {
        _carried = _carried.AddOrUpdate(board, transfer);
        return transfer switch {
            Transfer.Keys => ([(_kind, _kind)], []),
            Transfer.Text text => ([(s_text, text.Value)], []),
            Transfer.Files files => ([], files.Entries.Map(static INSPasteboardWriting (entry) => NSUrl.FromFilename(entry.FullName))),
            Transfer.Color color => ([], [AppKitAppearance.Tint(color.Value)]),
        };
    }

    private static NSPasteboardItem Itemized((string Kind, string Value) row) {
        NSPasteboardItem item = new();
        ignore(item.SetStringForType(row.Value, row.Kind));
        return item;
    }

    // --- [DRAGGING]

    internal NSDraggingItem[] Items(PaneChange.Lifted lifted, Option<NSImage> preview) {
        (Seq<(string Kind, string Value)> strings, Seq<INSPasteboardWriting> objects) = Contents(s_drag, lifted.Transfer);
        return [.. (strings.Map(static INSPasteboardWriting (row) => Itemized(row)) + objects).Map(writer => {
            NSDraggingItem item = new(writer);
            (from image in preview
             from pictured in lifted.Preview
             select (Image: image, Frame: new CGRect(pictured.Bounds.Left, pictured.Bounds.Top, pictured.Bounds.Width, pictured.Bounds.Height))).Match(
                Some: held => item.SetDraggingFrame(held.Frame, held.Image),
                None: () => item.DraggingFrame = new CGRect(lifted.At.X, lifted.At.Y, 1, 1));
            return item;
        })];
    }

    [Export("draggingSession:sourceOperationMaskForDraggingContext:")]
    public NSDragOperation Masked(NSDraggingSession session, NSDraggingContext context)
        => (context, _carried.Find(session.DraggingPasteboard.Name).Exists(static carried => carried is Transfer.Keys)) switch {
            (NSDraggingContext.WithinApplication, _) => NSDragOperation.Copy | NSDragOperation.Move | NSDragOperation.Generic,
            (NSDraggingContext.OutsideApplication, true) => NSDragOperation.None,
            (NSDraggingContext.OutsideApplication, false) => NSDragOperation.Copy,
        };

    [Export("draggingSession:endedAtPoint:operation:")]
    public void Ended(NSDraggingSession session, CGPoint _, NSDragOperation _1) => _carried = _carried.Remove(session.DraggingPasteboard.Name);
}
