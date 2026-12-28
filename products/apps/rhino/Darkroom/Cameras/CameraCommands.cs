using Darkroom.Grading;
using Darkroom.Queue.Planning;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;

namespace Darkroom.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CameraCommands {
    internal static CommandDefinition Camera { get; } = new("DarkroomCamera", static run => GradeCommands.Worked(run, "Command.Camera",
        ("Add", Workspace.Read(run.Document).Bind(static workspace => CameraMotion.Add(workspace, None))),
        ("Play", Moving(run, static (workspace, entry, series) =>
            Workspace.Write(workspace.Document, view => view with { Entry = Some(entry.Id) }) >> CameraNavigation.Play(workspace, entry, series))),
        ("Stop", CameraNavigation.Stop(run.Document)),
        ("Frame", Moving(run, static (workspace, entry, series) => Prompt.Of(Wording.Write(LocalText.Culture, "Camera.Frame"),
            new ValueRequest<int>(new Domain<int>.Measured(Scale.Count.Within(1d, series.Count))) {
                Default = workspace.View.CameraFrame.Filter(held => held.Entry == entry.Id).Map(static held => held.Frame + 1),
            }).Ask(workspace.Document).Bind(entered => CameraNavigation.Seek(workspace.Document, entry, entered.Value - 1)))),
        ("Remove", Moving(run, static (workspace, entry, _) => CameraRows.Stilled(workspace.Document, entry.Id)))));

    private static IO<Unit> Moving(CommandRun run, Func<Workspace, QueuedRender, AnimationSeries, IO<Unit>> act)
        => from workspace in Workspace.Read(run.Document)
           from chosen in GradeCommands.Chosen(run.Document, "Command.WhichMove", workspace.Queue.Entries.Choose(static entry =>
               entry.Series.Filter(static series => series.Moves).Map(series => (Entry: entry, Series: series))).Strict(), static row => row.Entry.Label)
           from acted in act(workspace, chosen.Entry, chosen.Series)
           select acted;
}
