using System.Diagnostics;
using AppKit;
using Foundation;
using ObjCRuntime;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Wacton.Unicolour;

namespace Rasm.Skia.AppKit.Input;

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
