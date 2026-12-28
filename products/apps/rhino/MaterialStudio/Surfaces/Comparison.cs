using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;

namespace MaterialStudio.Surfaces;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Comparison {
    private static Fin<StudioState> Exchanged(StudioState state)
        => state.Bench.Rival.ToFin(Fault.Of(RhinoReason.Missing, nameof(Workbench.Rival)))
            .Map(rival => state with { Bench = state.Bench.With(rival) with { Rival = Some(state.Bench.Subject), ShowsRival = state.Bench.ShowsRival } });

    internal static Field<StudioState, bool> Flick { get; } = Row.Of(static (StudioState state) => state.Bench.ShowsRival)
        .Styled(keys: Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Tab) { Modifiers = KeyModifiers.None })) with {
        Name = "Show the other",
        Shown = static state => state.Rival.IsSome,
        Help = "Switch the wall between the two candidates in place.",
    };

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>(
            Row.Show<StudioState>("Candidates", static state => new View.Text(state.Rival.Match(
                Some: other => $"{state.Title}, against {other.Title}",
                None: static () => "Choose Compare with This on any tile in Find.")) { Role = TypeRole.Note }),
            Flick,
            Row.Change<StudioState>("Exchange", Exchanged) with {
                Shown = static state => state.Rival.IsSome,
                Help = "Edit the other candidate and compare it with this one.",
            }),
        new Group<StudioState>(
            Row.Run<StudioState>("Keep This", static state => Kept(state, state.Held, state.Bench.Subject)),
            Row.Run<StudioState>("Keep the Other", static state => state.Bench.Rival.Bind(subject => state.Rival.Map(other => (Subject: subject, Other: other)))
                .ToFin(Fault.Of(RhinoReason.Missing, nameof(Workbench.Rival))).Bind(rival => Kept(state, rival.Other, rival.Subject)))) {
            Name = "Decide",
            Shown = static state => state.Rival.IsSome,
        },
    ];

    private static Fin<IO<Unit>> Kept(StudioState state, Candidate candidate, Subject subject)
        => state.Reach.Target(state).Match(
            Some: target => state.Assign(candidate, target),
            None: () => state.Bring(bench => bench.With(subject)));
}
