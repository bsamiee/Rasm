using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;

namespace Darkroom.Queue;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class QueueCommands {
    private static readonly Seq<Key> s_placed = [new Key.Named(nameof(QueuedRender.Id)), new Key.Named(nameof(QueuedRender.View))];

    public static CommandDefinition Queue { get; } = new("DarkroomQueue", new CommandInput.Document(static run => Queued(run.Document)));

    public static CommandDefinition RenderJob { get; } = new("DarkroomRenderJob", new CommandInput.Document(QueueRun.Job));

    public static Seq<CommandDefinition> All { get; } = [Queue, RenderJob];

    // --- [STAGES]

    private static IO<Unit> Queued(RhinoDoc doc)
        => from held in RenderQueue.Of(doc).Read.Map(static read => read.Head.IfNone(RenderQueue.Empty))
           from shown in Shown(held)
           from current in atomIO(held)
           from act in new Stages<QueuedRender, RunAct>(QueuedRender.Of(new RenderView.Active()), draft => Asked(doc, current, draft)) {
               Properties = Property.Derived<QueuedRender>().Filter(static property => !s_placed.Exists(key => key == property.Key)),
           }.Ask(doc).Map(static chosen => Some(chosen))
               | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<RunAct>.None))
           from acted in act.Traverse(chosen => QueueRun.Act(doc, chosen)).As()
           select unit;

    private static Prompt<StageStep<QueuedRender, RunAct>> Asked(RhinoDoc doc, Atom<RenderQueue> current, QueuedRender draft)
        => Prompt.Of("Render queue", new ValueRequest<Unit>(new Domain<Unit>.Any()), static _ => IO.fail<StageStep<QueuedRender, RunAct>>(Errors.Cancelled)) with {
            Options = Some(PromptOptions.Of<(RenderQueue Queue, Option<RunAct> Act), StageStep<QueuedRender, RunAct>>(
                [], (current.Value, Option<RunAct>.None), commit => Changed(doc, current, draft, commit), Commands(doc, draft))),
            Accepts = new() { Nothing = Some(new NothingEntry<StageStep<QueuedRender, RunAct>>(None, IO.fail<StageStep<QueuedRender, RunAct>>(Errors.Cancelled))) },
        };

    private static IO<StageStep<QueuedRender, RunAct>> Changed(RhinoDoc doc, Atom<RenderQueue> current, QueuedRender draft, Commit<(RenderQueue Queue, Option<RunAct> Act)> commit)
        => from held in current.ValueIO
           from next in IO.lift(commit.Change((held, Option<RunAct>.None)))
           let touched = next.Queue.Entries.Filter(entry => !held.Entries.Exists(kept => kept == entry)) + held.Entries.Filter(entry => !next.Queue.Entries.Exists(kept => kept == entry))
           from step in next.Act.Match(
               Some: static act => IO.pure<StageStep<QueuedRender, RunAct>>(new StageStep<QueuedRender, RunAct>.Done(act)),
               None: () =>
                   from written in when(!touched.IsEmpty, RenderQueue.Of(doc).Write(new Commit<RenderQueue>(
                       string.Join(' ', touched.Map(static entry => entry.Label).Distinct().Cons(commit.Name)),
                       queue => commit.Change((queue, Option<RunAct>.None)).Map(static made => made.Queue)))).As()
                   from read in RenderQueue.Of(doc).Read.Map(static queue => queue.Head.IfNone(RenderQueue.Empty))
                   from swapped in current.SwapIO(_ => read)
                   from shown in Shown(read)
                   select (StageStep<QueuedRender, RunAct>)new StageStep<QueuedRender, RunAct>.Next(draft) { Undoable = false })
           select step;

    // --- [COMMANDS]

    private static Seq<Command<(RenderQueue Queue, Option<RunAct> Act)>> Commands(RhinoDoc doc, QueuedRender draft)
        => [
            Row.Choose<(RenderQueue Queue, Option<RunAct> Act), RenderView>("Add", static state => state.Queue.Offered,
                    (state, view) => Fin.Succ((state.Queue.Added(draft with { Id = Guid.CreateVersion7(), View = view }), Option<RunAct>.None))) with {
                Face = (_, view) => new Item<RenderView>((draft with { View = view }).Label),
            },
            Row.Choose<(RenderQueue Queue, Option<RunAct> Act), QueuedRender>("Remove", static state => state.Queue.Entries,
                static (state, entry) => Fin.Succ((state.Queue.Removed(entry.Id), Option<RunAct>.None))) with { Face = Entry },
            Row.Choose<(RenderQueue Queue, Option<RunAct> Act), QueuedRender>("Switch", static state => state.Queue.Entries,
                static (state, entry) => Fin.Succ((state.Queue.Replaced(entry with { Active = !entry.Active }), Option<RunAct>.None))) with { Face = Entry },
            Row.Run<(RenderQueue Queue, Option<RunAct> Act)>("SunStudy", _ => Fin.Succ(SunStudy(doc, draft))),
            Row.Choose<(RenderQueue Queue, Option<RunAct> Act), QueueTarget>(nameof(RunAct.Start), static state => Targets(state.Queue),
                static (state, target) => Fin.Succ((state.Queue, Some<RunAct>(new RunAct.Start(target))))) with {
                Face = static (_, target) => new Item<QueueTarget>(target switch {
                    QueueTarget.Here => nameof(QueueTarget.Here),
                    QueueTarget.JobFile => nameof(QueueTarget.JobFile),
                    QueueTarget.OtherRhino { Quits: true } => "Handoff",
                    QueueTarget.OtherRhino => nameof(QueueTarget.OtherRhino),
                }),
            },
            Row.Change<(RenderQueue Queue, Option<RunAct> Act)>(nameof(RunAct.Resume), static state => Fin.Succ((state.Queue, Some<RunAct>(new RunAct.Resume())))),
            Row.Change<(RenderQueue Queue, Option<RunAct> Act)>(nameof(RunAct.Stop), static state => Fin.Succ((state.Queue, Some<RunAct>(new RunAct.Stop())))),
        ];

    private static Seq<QueueTarget> Targets(RenderQueue queue)
        => [
            new QueueTarget.Here(),
            new QueueTarget.JobFile(QueueTarget.Jobs(queue.Output.Folder), queue.Output.Stem),
            new QueueTarget.OtherRhino(QueueTarget.Jobs(queue.Output.Folder), queue.Output.Stem),
            new QueueTarget.OtherRhino(QueueTarget.Jobs(queue.Output.Folder), queue.Output.Stem) { Quits = true },
        ];

    private static Item<QueuedRender> Entry((RenderQueue Queue, Option<RunAct> Act) state, QueuedRender entry) => new(entry.Label) { Note = Conversions.Present(!entry.Active, "(off)") };

    private static IO<Unit> SunStudy(RhinoDoc doc, QueuedRender draft)
        => (from properties in use(() => doc.AnimationProperties)
            from window in IO.lift(SunWindow.Read(properties).Bind(found => found.ToFin(Fault.Of(DarkroomReason.SunStudy, doc.Name))))
            let entry = draft with { Id = Guid.CreateVersion7(), View = new RenderView.Active(), Sun = Some(window) }
            from added in RenderQueue.Of(doc).Write(new Commit<RenderQueue>($"SunStudy {entry.Label}", queue => queue.Added(entry)))
            select unit).Bracket();

    private static IO<Unit> Shown(RenderQueue queue)
        => IO.lift(() => queue.Entries.Iter((index, entry) => RhinoApp.WriteLine(entry.Active switch {
            true => LocalText.Of("{0}: {1}", index + 1, entry.Label).Local,
            false => LocalText.Of("{0}: {1} (off)", index + 1, entry.Label).Local,
        })));
}
