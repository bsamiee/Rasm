using System.ComponentModel;

namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How what a person picks joins what is selected")]
[SmartEnum]
public sealed partial class SelectionChange {
    public static readonly SelectionChange Replace = new();
    public static readonly SelectionChange Include = new();
    public static readonly SelectionChange Exclude = new();
    public static readonly SelectionChange Toggle = new();

    [Description("What stays selected keeps its order, and what comes in follows it")]
    public Seq<T> Applied<T>(Seq<T> held, Seq<T> picked)
        => Switch(
            (Held: held, Picked: picked),
            replace: static rows => rows.Picked,
            include: static rows => rows.Held + Without(rows.Picked, rows.Held),
            exclude: static rows => Without(rows.Held, rows.Picked),
            toggle: static rows => Without(rows.Held, rows.Picked) + Without(rows.Picked, rows.Held));

    private static Seq<T> Without<T>(Seq<T> rows, Seq<T> removed) {
        HashSet<T> gone = toHashSet(removed);
        return rows.Filter(row => !gone.Contains(row));
    }
}
