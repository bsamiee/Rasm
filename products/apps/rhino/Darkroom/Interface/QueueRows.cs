using Darkroom.Queue;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class QueueRows {

    // --- [ENTRIES]

    public static Items<DarkroomState, QueuedRender> Entries { get; } = Row.Each(static (DarkroomState room) => room.Queue.Entries) with {
        Arrangement = new Arrangement.Frames { Height = new Sizing.Fixed(new Metric.Points(64f)) },
        Selected = Some<Field<DarkroomState>>(Row.Of(static (DarkroomState room) => room.View.Entry)),
        Added = Some<Command<DarkroomState>>(Row.Choose("Add view", static (DarkroomState room) => room.Queue.Offered, static (room, view) => room with { Queue = room.Queue.Added(QueuedRender.Of(view)) })),
        Face = static (room, entry) => new Item<QueuedRender>(entry.Label) {
            Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, entry, room.Run.Of(entry.Id), room.View.Moment, room.Run.Kept), size => RenderPicture.Of(room, entry, size))),
            On = Some(Row.Of(static (QueuedRender held) => held.Active)),
            Progress = room.Run.Of(entry.Id),
            Note = room.Run.Missing(entry.Id) || room.Run.Skipped(entry.Id),
            Actions = [Row.Run<QueuedRender>("Render again", held => QueueRun.Act(room.Document, new RunAct.Now(held)))],
        },
    };

    // --- [GROUPS]

    public static Seq<Group<DarkroomState>> Groups { get; } = [
        new(
            Entries,
            Row.Run<DarkroomState>("Add animation", static room => RenderQueue.Animated(room.Document, QueuedRender.Of(new RenderView.Active()))),
            Row.Change("Add region", static (DarkroomState room) => room with { Queue = room.Queue.Added(room.Now) }) with { Shown = static room => room.View.Region.IsSome },
            Row.Change("Clear region", static (DarkroomState room) => room with { View = room.View with { Region = None } }) with { Shown = static room => room.View.Region.IsSome }),
        .. Group.Derived<QueuedRender>().Map(static group => group.Under<DarkroomState>(static room => room.Chosen, static (room, entry) => room with { Queue = room.Queue.Replaced(entry) })),
        new(
            Row.Of(static (DarkroomState room) => room.Run.Estimate),
            new Display<DarkroomState>(static (room, _) => room.Run.Summary(QueueRun.Zone).Map(static View (text) => new View.Text(text) { Role = TypeRole.Note })) { Name = "Status" }),
        new(Row.Show<DarkroomState>("Night", Night)) { Shown = static room => room.Run.Estimate.IsSome },
        new(
            Row.Of(static (DarkroomState room) => room.Queue.Priority),
            Row.Of(static (DarkroomState room) => room.Queue.Starts),
            Row.Run<DarkroomState>("Start", static room => QueueRun.Act(room.Document, new RunAct.Start(new QueueTarget.Here()))) with { Emphasis = Emphasis.Primary },
            Row.Run<DarkroomState>("Hand over", static room => HandedOver(room)),
            Row.Run<DarkroomState>("Resume", static room => QueueRun.Act(room.Document, new RunAct.Resume())) with { Shown = static room => room.Run.Interrupted },
            Row.Run<DarkroomState>("Stop", static room => QueueRun.Act(room.Document, new RunAct.Stop())) with { Emphasis = Emphasis.Destructive, Shown = static room => room.Run.Running }),
        new(
            Row.Each(static (DarkroomState room) => room.Run.Findings.Found) with { Face = Found, Removable = false, Ordered = false },
            Row.Change("Leave failing views out", static (DarkroomState room) => room with { Queue = room.Run.Passing(room.Queue) })) {
            Name = "Checks",
            On = Some(Row.Of(static (DarkroomState room) => room.View.Checks)),
        }];

    public static Command<DarkroomState> Settings { get; } = Row.Run<DarkroomState>("Settings", static room => DarkroomSettings.Page.Show(room.Document));

    // --- [RUNS]

    private static IO<Unit> HandedOver(DarkroomState room)
        => from answer in DarkroomPanel.Asked(room.Document, new Question<QueueTarget>(
               "Hand over", new QueueTarget.JobFile(QueueTarget.Jobs(room.Queue.Output.Folder), room.Queue.Output.Stem), Group.Derived<QueueTarget>()) {
            Accept = Some("Hand over"),
        })
           from handed in answer.Traverse(target => unless(room.View.Marked.IsEmpty, RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>("Hand over", queue =>
                   queue with { Entries = queue.Entries.Map(entry => entry with { Active = room.View.Marked.Contains(entry.Id) }) })))
               .As()
               .Bind(_ => QueueRun.Act(room.Document, new RunAct.Start(target)))).As()
           select unit;

    private static Item<RenderFinding> Found(DarkroomState room, RenderFinding finding)
        => new(finding.Reason.Message) {
            Section = finding.Grade.ToString(),
            Note = finding.Job.Bind(index => room.Run.Planned.At(index)).Bind(id => room.Queue.Entries.Find(entry => entry.Id == id)).Map(static entry => entry.Label),
            Actions = finding.Remedy.Map(static remedy => (Command<RenderFinding>)Row.Run<RenderFinding>(remedy.Caption, _ => remedy.Run)).ToSeq()
                + finding.Objects.IsEmpty switch {
                    true => [],
                    false => Seq<Command<RenderFinding>>(Row.Run<RenderFinding>("Select objects", held => IO.lift(() => ignore(room.Document.Objects.Select(held.Objects))))),
                },
        };

    // --- [NIGHT]

    private static View Night(DarkroomState room)
        => room.Run.Estimate.Bind(static estimate => estimate.Prediction.Map(prediction => (Estimate: estimate, Prediction: prediction)))
            .Map(held => (held.Estimate, Rate: held.Prediction.Remaining.TotalSeconds / long.Max(held.Estimate.Total - held.Estimate.Completed, 1L), held.Prediction.Finish))
            .Map(timed => (timed.Estimate, timed.Rate, Origin: timed.Finish - NodaTime.Duration.FromSeconds(timed.Rate * timed.Estimate.Total)))
            .ToFin(Fault.Of(DarkroomReason.Missing, nameof(QueueEstimate.Prediction)))
            .Bind(timed =>
                from domain in AxisRange.Validated(0f, (float)(timed.Rate * long.Max(timed.Estimate.Total, 1L)))
                from axis in Axis.Time.Validated(domain, timed.Origin, NodaTime.DateTimeZoneProviders.Tzdb.GetSystemDefault())
                let cues = room.Queue.Entries.Filter(static entry => entry.Active)
                    .Map(entry => (Entry: entry, Frames: room.Run.Of(entry.Id).Bind(static progress => progress switch {
                        Progress.Running { Work: var work } => work.Map(static held => held.Total),
                        Progress.Waiting or Progress.Done or Progress.Failed => None,
                    }).IfNone(1L)))
                    .Scan((Entry: Option<QueuedRender>.None, From: 0L, To: 0L), static (held, row) => (Some(row.Entry), held.To, held.To + row.Frames))
                    .Tail
                    .Choose(row => row.Entry.Map(entry => (Key: entry.Id, Cue: (Cue)new Cue.Clip(AxisRange.Around((float)(row.From * timed.Rate), (float)(row.To * timed.Rate)).IfNone(domain)))))
                    .Strict()
                let lanes = Seq(new Lane<QueuedRender>(new Key.Named("Night"), "Night", room.Queue.Entries.Filter(static entry => entry.Active)))
                select (View)new Timeline<QueuedRender>(
                    new PlotPlane.Track(PhysicalAxis.Horizontal, axis),
                    new Bound<Seq<Lane<QueuedRender>>>(new Key.Named("Night"), "Night", Some(lanes), static _ => unitIO),
                    static entry => new Key.Named(entry.Id.ToString("N")),
                    Lens<QueuedRender, Cue>.New(entry => cues.Find(held => held.Key == entry.Id).Map(static held => held.Cue).IfNone(() => new Cue.Clip(domain)), static _ => static entry => entry)) {
                    Playhead = Some(new Bound<float>(new Key.Named("Done"), "Done", Some((float)(timed.Estimate.Completed * timed.Rate)), static _ => unitIO)),
                })
            .IfFail(static error => new View.Text(error.Message) { Role = TypeRole.Note });
}
