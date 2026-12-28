using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Sessions;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Items of a list or a graph, each by the keys that lead to it")]
public sealed record CarriedItems(Seq<Seq<Key>> Paths) {
    [Description("The items themselves in the same order, for a setting that holds one of their kind. None where a source gives its keys alone")]
    public Seq<object> Values { get; init; }
}

[Description("What a drag or the clipboard carries: items, files, text, a color, or a picture as the bytes of a PNG file")]
public readonly union DataTransfer(CarriedItems, Seq<FileSystemInfo>, string, Unicolour, SKData) {
    private static readonly Atom<(Option<(string Token, DataTransfer Held)> Dragged, Option<(string Token, DataTransfer Held)> Copied)> s_lent =
        Atom((Option<(string Token, DataTransfer Held)>.None, Option<(string Token, DataTransfer Held)>.None));

    [Description("Format of the text that stands for a value on a clipboard or a drag, beside the formats other applications read")]
    public const string Format = "private.interface-transfer";

    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Value}");

    [Description("Text to write under Format, where no other format holds the value whole. It stands for the value until the next drag or the next copy")]
    public Option<string> Lend(bool copied = false) => this is CarriedItems or Unicolour ? Some(Lent(this, copied)) : None;

    [Description("The value a text read under Format stands for, while this process holds it")]
    public static Option<DataTransfer> Read(Option<string> token)
        => Seq(s_lent.Value.Dragged, s_lent.Value.Copied).Somes().Find(lent => token == Some(lent.Token)).Map(static lent => lent.Held);

    public static Option<DataTransfer> Files(IEnumerable<string> paths) {
        Seq<FileSystemInfo> entries = toSeq(paths).Filter(static path => path.Length > 0)
            .Map(static FileSystemInfo (path) => Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path)).Strict();
        return entries.IsEmpty ? None : Some<DataTransfer>(entries);
    }

    [Description("What a clipboard holds as text, as a picture or as both. An address beside a picture tells where the picture is from, and any other text beside one is what the picture shows")]
    public static Option<DataTransfer> Read(Option<string> text, Func<Option<SKData>> picture)
        => text.Filter(static held => !Uri.IsWellFormedUriString(held, UriKind.Absolute)).Map(static DataTransfer (held) => held)
            || picture().Map(static DataTransfer (held) => held) || text.Map(static DataTransfer (held) => held);

    private static string Lent(DataTransfer value, bool copied) {
        string token = Guid.NewGuid().ToString("N");
        _ = s_lent.Swap(held => copied ? (held.Dragged, Some((token, value))) : (Some((token, value)), held.Copied));
        return token;
    }
}

[SmartEnum]
public sealed partial class DropPosition {
    public static readonly DropPosition Before = new();
    public static readonly DropPosition Inside = new();
    public static readonly DropPosition After = new();

    internal static DropPosition At(Fraction along, bool nests)
        => !nests ? along < Fraction.Half ? Before : After
            : (int)((float)along * Items.Count) switch { 0 => Before, 1 => Inside, _ => After };
}

public sealed record Lift(Func<Seq<Key>, IO<DataTransfer>> Payload) {
    public Option<Func<Vector2, View>> Preview { get; init; }

    [Description("Follows the lifted keys beyond the panes, and answers whether they can land there. Step comes as the pointer moves, Commit where it is let go, Cancel when the drag is given up or something else takes it")]
    public Option<Func<Seq<Key>, Func<EditPhase, IO<bool>>>> Outside { get; init; }

    public static Lift Of(Func<Seq<Key>, DataTransfer> payload) => new(keys => IO.pure(payload(keys)));

    [Description("What a drag or Copy from a view takes: its own lift, else that of the nearest view around it before another choice")]
    internal static Option<Lift> At(PaneTree tree, Seq<Key> path)
        => path.Inits.Rev().Choose(tree.Index.Find)
            .TakeWhile(node => node.Path == path || !node.View.Behavior.Interaction.Exists(static held => held is Interaction.Choose)).Choose(static node => node.View.Behavior.Lift).Head;

    public static Lift Text(Func<Key, Option<string>> text) => Of(keys => string.Join('\n', keys.Choose(text)));
}

public sealed record Drop(Func<DataTransfer, Option<Key>, DropPosition, Fin<IO<Unit>>> Accepted) {
    public bool Nests { get; init; }

    [Description("Takes the keys a drag inside the panes took hold of, in whatever form their list hands them on, and says nothing to keys of another list")]
    internal Option<Func<Seq<Key>, DropPosition, Option<Fin<IO<Unit>>>>> Own { get; init; }

    [Description("Takes one kind of what a DataTransfer can hold and leaves the others to a drop around it")]
    public static Drop Of<T>(Func<T, Option<Key>, DropPosition, Fin<IO<Unit>>> accepted) where T : notnull
        => new((transfer, target, position) => transfer.Value is T held ? accepted(held, target, position) : Fault.Of(SkiaReason.Unfit, transfer));
}
