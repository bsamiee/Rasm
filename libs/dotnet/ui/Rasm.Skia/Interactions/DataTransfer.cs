using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Sessions;
using Wacton.Unicolour;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a drag or the clipboard carries: items, each by the keys that lead to it, files, text or a color")]
public readonly union DataTransfer(Seq<Seq<Key>>, Seq<FileSystemInfo>, string, Unicolour) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Value}");
}

[SmartEnum]
public sealed partial class Placement {
    public static readonly Placement Before = new();
    public static readonly Placement Inside = new();
    public static readonly Placement After = new();

    internal static Placement At(Fraction along, bool nests)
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

public sealed record Drop(Func<DataTransfer, Option<Key>, Placement, Fin<IO<Unit>>> Accepted) {
    public bool Nests { get; init; }

    [Description("Takes the keys a drag inside the panes took hold of, in whatever form their list hands them on, and says nothing to keys of another list")]
    internal Option<Func<Seq<Key>, Placement, Option<Fin<IO<Unit>>>>> Own { get; init; }

    [Description("Takes one kind of what a DataTransfer can hold and leaves the others to a drop around it")]
    public static Drop Of<T>(Func<T, Option<Key>, Placement, Fin<IO<Unit>>> accepted) where T : notnull
        => new((transfer, target, placement) => transfer.Value is T held ? accepted(held, target, placement) : Fault.Of(SkiaReason.Unfit, transfer));
}
