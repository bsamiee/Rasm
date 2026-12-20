using System.Numerics;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Presentation.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record Part {
    public sealed record Browse(FileRules Rules, Option<string> Current, Func<string, IO<Unit>> Chosen) : Part;
}

public closed record Transfer {
    public sealed record Keys(Seq<Seq<Key>> Paths) : Transfer;

    public sealed record Files(Seq<FileSystemInfo> Entries) : Transfer;

    public sealed record Text(string Value) : Transfer;

    public sealed record Color(Unicolour Value) : Transfer;
}

[SmartEnum]
public sealed partial class Placement {
    public static readonly Placement Before = new();
    public static readonly Placement Inside = new();
    public static readonly Placement After = new();

    internal static Placement At(Fraction along, bool nests)
        => nests
            ? Items[int.Min((int)((float)along * Items.Count), Items.Count - 1)]
            : along < Fraction.Half ? Before : After;
}

public sealed record Lift(Func<Seq<Key>, IO<Transfer>> Payload) {
    public Option<Func<Vector2, View>> Preview { get; init; }

    public static Lift Of(Func<Seq<Key>, Transfer> payload) => new(keys => IO.pure(payload(keys)));

    public static Lift Text(Func<Key, Option<string>> text) => Of(keys => new Transfer.Text(string.Join('\n', keys.Choose(text))));
}

public sealed record Drop(Func<Transfer, Option<Key>, Placement, Fin<IO<Unit>>> Accepted) {
    public bool Nests { get; init; }

    public static Drop Of<TCase>(Func<TCase, Option<Key>, Placement, Fin<IO<Unit>>> accepted) where TCase : Transfer
        => new((transfer, target, placement) => transfer is TCase held ? accepted(held, target, placement) : Fault.Of(PresentationReason.Unfit, transfer));
}
