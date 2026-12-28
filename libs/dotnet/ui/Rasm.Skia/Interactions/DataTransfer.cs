using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Sessions;
using Wacton.Unicolour;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DataTransfer {
    public sealed record Keys(Seq<Seq<Key>> Paths) : DataTransfer;

    public sealed record Files(Seq<FileSystemInfo> Entries) : DataTransfer;

    public sealed record Text(string Value) : DataTransfer;

    public sealed record Color(Unicolour Value) : DataTransfer;

    [Description("Keys of the items a drag inside the panes took hold of, whatever form their list gave them")]
    internal Seq<Key> Origin { get; init; }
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

    public static Lift Text(Func<Key, Option<string>> text) => Of(keys => new DataTransfer.Text(string.Join('\n', keys.Choose(text))));
}

public sealed record Drop(Func<DataTransfer, Option<Key>, Placement, Fin<IO<Unit>>> Accepted) {
    public bool Nests { get; init; }

    public static Drop Of<TCase>(Func<TCase, Option<Key>, Placement, Fin<IO<Unit>>> accepted) where TCase : DataTransfer
        => new((transfer, target, placement) => transfer is TCase held ? accepted(held, target, placement) : Fault.Of(SkiaReason.Unfit, transfer));
}
