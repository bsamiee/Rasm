using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rhino;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed record ArchIncrements(bool Enabled = true, bool PartsOfSpan = false) {
    private static readonly Atom<ArchIncrements> s_current = Atom(new ArchIncrements());
    private static readonly int s_binaryPrecision = double.ILogB(1d / (double.BitIncrement(1d) - 1d));

    internal static ArchIncrements Current => s_current.Value;
    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_current).Signal();

    private static IO<Preference<ArchIncrements>> Store => IO.lift(static () => SettingsNode.Current
        .Map(static node => Preference.Of(node, new Key.Named(nameof(ArchIncrements)), new ArchIncrements())));

    internal static IO<Unit> Load => Store.Bind(static store => store.Read.Bind(Applied));

    private static IO<Unit> Applied(ArchIncrements next) => s_current.SwapMaybeIO(prior => prior == next ? None : Some(next)).Map(unit);

    internal Seq<Graduation> Lengths(DocumentUnits units, double span)
        => PartsOfSpan
            ? Dyadic(span, -int.Clamp(double.ILogB(span / units.Tolerances.Absolute), 0, s_binaryPrecision), 0)
            : Graduation.Linear(units);

    internal static Seq<Graduation> Dyadic(double start, int from, int to)
        => toSeq(Range(from, int.Max(0, to - from + 1))).Map(power => new Graduation(double.ScaleB(start, power), Scale.Length.Notation));

    internal static CommandDefinition Definition { get; } = new(nameof(ArchIncrements), new CommandInput.Document(static run =>
        from store in Store
        from current in store.Read
        from next in (Prompt.Of("Arch increments", new ValueRequest<Unit>(new Domain<Unit>.Any()), _ => IO.pure(current)) with {
            Options = PromptOptions.Choose<ArchIncrements>([
                ("Units", static _ => IO.pure(new ArchIncrements())),
                ("Span", static _ => IO.pure(new ArchIncrements(PartsOfSpan: true))),
                ("Off", _ => IO.pure(current with { Enabled = false })),
                ("Toggle", _ => IO.pure(current with { Enabled = !current.Enabled })),
                ("ChangeUnits", _ => IO.pure(new ArchIncrements(PartsOfSpan: !current.PartsOfSpan))),
            ]),
            Accepts = new() { Nothing = new NothingEntry<ArchIncrements>(None, IO.pure(current with { Enabled = !current.Enabled })) },
        }).Ask(run.Document)
        from saved in store.Write(next)
        from changed in Applied(next)
        from told in CommandRun.Tell((next.Enabled, next.PartsOfSpan) switch {
            (true, true) => "Arch increments in parts of the span",
            (true, false) => "Arch increments in document units",
            (false, _) => "Arch increments off",
        })
        select unit)) {
        Presentation = new(nameof(ArchIncrements)) {
            Caption = "Increments", Help = "Step by the arch's own increments when Grid Snap is off", Icon = ArchesPlugIn.Icon("Grid"),
        },
    };

    internal static CommandItem<Macro>.Run Item => Definition.Item with {
        Action = Macro.Of(Definition, new MacroStep.Enter()),
        Marked = new Condition<Option<RhinoDoc>>(static _ => IO.lift(static () => Current.Enabled)) {
            Menus = true,
            Changed = static _ => ArchIncrements.Changed,
        },
        Alternate = new CommandItem<Macro>.Run(Definition.Presentation with { Caption = "Change increment units" },
            Macro.Of(Definition, new MacroStep.Literal(new ScriptValue.Named("ChangeUnits")))),
    };
}
