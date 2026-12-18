using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rhino;

namespace Arches.Commands;

internal sealed record ArchIncrements(bool Enabled = true, bool PartsOfSpan = false) {
    private static readonly Atom<ArchIncrements> s_current = Atom(new ArchIncrements());
    private static readonly Notation.Spatial s_length = new();
    private static readonly int s_binaryPrecision = double.ILogB(1d / (double.BitIncrement(1d) - 1d));

    internal static ArchIncrements Current => s_current.Value;

    private static IO<Preference<ArchIncrements>> Store => IO.lift(static () => SettingsNode.Current
        .Map(static node => Preference.Of(node, new Key.Named(nameof(ArchIncrements)), new ArchIncrements())));

    internal static IO<Unit> Load => Store.Bind(static store => store.Read.Bind(Changed));

    private static IO<Unit> Changed(ArchIncrements next) => s_current.SwapIO(_ => next).Map(unit);

    internal Seq<Graduation> Lengths(ArchState state)
        => PartsOfSpan
            ? toSeq(Enumerable.Range(0, s_binaryPrecision + 1).Reverse()
                .Select(power => new Graduation(double.ScaleB(state.Span, -power), s_length)))
            : Graduation.Number(7 - (int)double.Floor(double.Log10(state.Span * state.Metres)), s_length)
                .Map(tick => tick with { Step = tick.Step * state.Metre });

    internal static CommandDefinition Definition { get; } = new(nameof(ArchIncrements), new CommandInput.Document(static run =>
        from store in Store
        from current in store.Read
        from next in (Prompt.Of("Arch increments", new ValueRequest<Unit>(new Domain<Unit>.Any()), _ => IO.pure(current)) with {
            Options = PromptOptions.Choose<ArchIncrements>([
                ("Metres", static _ => IO.pure(new ArchIncrements())),
                ("Span", static _ => IO.pure(new ArchIncrements(PartsOfSpan: true))),
                ("Off", _ => IO.pure(current with { Enabled = false })),
                ("Toggle", _ => IO.pure(current with { Enabled = !current.Enabled })),
                ("ChangeUnits", _ => IO.pure(new ArchIncrements(PartsOfSpan: !current.PartsOfSpan))),
            ]),
            Accepts = new() { Nothing = new NothingEntry<ArchIncrements>(None, IO.pure(current with { Enabled = !current.Enabled })) },
        }).Ask(run.Document)
        from saved in store.Write(next)
        from changed in Changed(next)
        from told in CommandRun.Tell((next.Enabled, next.PartsOfSpan) switch {
            (true, true) => "Arch increments in parts of the span",
            (true, false) => "Arch increments in metres",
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
            Changed = static _ => HostEvent.Of(s_current).Signal(),
        },
        Alternate = new CommandItem<Macro>.Run(Definition.Presentation with { Caption = "Change increment units" },
            Macro.Of(Definition, new MacroStep.Literal(new ScriptValue.Named("ChangeUnits")))),
    };
}
