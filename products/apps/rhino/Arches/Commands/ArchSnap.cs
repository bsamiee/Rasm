using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rhino;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum SnapSize { Units, Span }

internal sealed record ArchSnap(bool Enabled = true, SnapSize SnapSize = SnapSize.Units) {
    private static readonly Atom<ArchSnap> s_current = Atom(new ArchSnap());
    private static readonly Preference<ArchSnap> s_stored = Preference.Current(new ArchSnap());
    private static readonly int s_binaryPrecision = double.ILogB(1d / (double.BitIncrement(1d) - 1d));

    private static readonly Property<ArchSnap, SnapSize> s_size = Property.Of(static (ArchSnap snap) => snap.SnapSize, static (snap, size) => snap with { Enabled = true, SnapSize = size });

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_current).Signal();

    internal static CommandDefinition Definition { get; } = new(nameof(ArchSnap), static run =>
        from current in s_stored.Read
        from next in Prompt.Choose("Arch snap", IO.pure(current with { Enabled = !current.Enabled }),
            PromptOptions.Of([s_size], current, change => IO.lift(() => change.Change(current)), [
                Row.Change<ArchSnap>("On", static snap => snap with { Enabled = true }),
                Row.Change<ArchSnap>("Off", static snap => snap with { Enabled = false }),
                Row.Change<ArchSnap>("Toggle", static snap => snap with { Enabled = !snap.Enabled }),
            ])).Ask(run.Document)
        from saved in s_stored.Write(next)
        from changed in Applied(next)
        from told in Notice.Tell((next.Enabled, next.SnapSize) switch {
            (true, SnapSize.Span) => "Arch snap on, in parts of the span",
            (true, _) => "Arch snap on, in document units",
            (false, _) => "Arch snap off",
        })
        select unit, CommandProperties.Of(Some(new ArchSnap()), [s_size])) {
        Presentation = new(nameof(ArchSnap)) {
            Caption = "Snap", Help = "Snap the parts of an arch to steps of a length or of its span while grid snap is off", Icon = ArchesPlugIn.Icon("Grid"),
        },
    };

    internal static ArchSnap Current => s_current.Value;

    internal static IO<Unit> Load => s_stored.Read.Bind(Applied);

    internal static CommandItem<Macro>.Run Item => Definition.Item with {
        Action = Macro.Of(Definition, ScriptWord.Create("Toggle")),
        Marked = new Condition<Option<RhinoDoc>>(static _ => IO.lift(static () => Current.Enabled)) {
            Menus = true,
            Changed = static _ => Changed,
        },
        Alternate = new CommandItem<Macro>.Run(Definition.Presentation with { Caption = "Snap to units or span" }, Macro.Of(Definition, ScriptWord.Create(nameof(SnapSize)))),
    };

    private static IO<Unit> Applied(ArchSnap next) => s_current.SwapMaybeIO(prior => prior == next ? None : Some(next)).Map(unit);

    internal Seq<Graduation> Lengths(DocumentUnits units, double span)
        => SnapSize is SnapSize.Span
            ? Dyadic(span, -int.Clamp(double.ILogB(span / units.Tolerances.Absolute), 0, s_binaryPrecision), 0)
            : Graduation.Linear(units);

    internal static Seq<Graduation> Dyadic(double start, int from, int to)
        => toSeq(Range(from, int.Max(0, to - from + 1))).Map(power => new Graduation(double.ScaleB(start, power), Scale.Length.Notation));
}
