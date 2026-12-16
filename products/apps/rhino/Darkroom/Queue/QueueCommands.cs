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
        => from held in RenderQueue.Read(doc)
           from shown in Shown(held)
           from act in new Stages<Menu, RunAct>(new Menu(QueuedRender.Of(new RenderView.Active()), held), static _ =>
                   Prompt.Of("Render queue", new ValueRequest<Unit>(new Domain<Unit>.Any()), static _ => IO.fail<StageStep<Menu, RunAct>>(Errors.Cancelled)) with {
                       Accepts = new() { Nothing = Some(new NothingEntry<StageStep<Menu, RunAct>>(None, IO.fail<StageStep<Menu, RunAct>>(Errors.Cancelled))) },
                   }) {
               Properties = Property.Derived<Menu>()
                   .Filter(static property => property.Key is Key.Path { Segments: [Key.Named { Name: nameof(Menu.Draft) }, var member] } && !s_placed.Exists(key => key == member)),
               Commands = Commands(doc),
               Changed = (menu, commit) => Changed(doc, menu, commit),
           }.Ask(doc).Map(static chosen => Some(chosen))
               | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<RunAct>.None))
           from acted in act.Traverse(chosen => QueueRun.Act(doc, chosen)).As()
           select unit;

    private static IO<StageStep<Menu, RunAct>> Changed(RhinoDoc doc, Menu menu, Commit<Menu> commit)
        => from next in IO.lift(commit.Change(menu))
           let touched = next.Queue.Entries.Filter(entry => !menu.Queue.Entries.Exists(kept => kept == entry)) + menu.Queue.Entries.Filter(entry => !next.Queue.Entries.Exists(kept => kept == entry))
           from step in next.Act.Match(
               Some: static act => IO.pure<StageStep<Menu, RunAct>>(new StageStep<Menu, RunAct>.Done(act)),
               None: () =>
                   from written in when(!touched.IsEmpty, RenderQueue.Of(doc).Write(new Commit<RenderQueue>(
                       string.Join(' ', commit.Name.Cons(touched.Map(static entry => entry.Label).Distinct())),
                       queue => commit.Change(menu with { Queue = queue }).Map(static made => made.Queue)))).As()
                   from read in RenderQueue.Read(doc)
                   from shown in Shown(read)
                   select (StageStep<Menu, RunAct>)new StageStep<Menu, RunAct>.Next(next with { Queue = read }) { Undoable = false })
           select step;

    // --- [COMMANDS]

    private static Seq<Command<Menu>> Commands(RhinoDoc doc)
        => [
            Row.Choose<Menu, RenderView>("Add", static menu => menu.Queue.Offered,
                    static (menu, view) => menu with { Queue = menu.Queue.Added(menu.Draft with { Id = Guid.CreateVersion7(), View = view }) }) with {
                Face = static (menu, view) => new Item<RenderView>((menu.Draft with { View = view }).Label),
            },
            Row.Choose<Menu, QueuedRender>("Remove", static menu => menu.Queue.Entries, static (menu, entry) => menu with { Queue = menu.Queue.Removed(entry.Id) }) with { Face = Entry },
            Row.Choose<Menu, QueuedRender>("Switch", static menu => menu.Queue.Entries,
                static (menu, entry) => menu with { Queue = menu.Queue.Replaced(entry with { Active = !entry.Active }) }) with { Face = Entry },
            Row.Run<Menu>("SunStudy", menu => SunStudy(doc, menu.Draft)),
            Row.Choose<Menu, QueueTarget>(nameof(RunAct.Start), static menu => Targets(menu.Queue), static (menu, target) => menu with { Act = Some<RunAct>(new RunAct.Start(target)) }) with {
                Face = static (_, target) => new Item<QueueTarget>(target switch {
                    QueueTarget.Here => nameof(QueueTarget.Here),
                    QueueTarget.JobFile => nameof(QueueTarget.JobFile),
                    QueueTarget.OtherRhino { Quits: true } => "Handoff",
                    QueueTarget.OtherRhino => nameof(QueueTarget.OtherRhino),
                }),
            },
            Row.Change<Menu>(nameof(RunAct.Resume), static menu => menu with { Act = Some<RunAct>(new RunAct.Resume()) }),
            Row.Change<Menu>(nameof(RunAct.Stop), static menu => menu with { Act = Some<RunAct>(new RunAct.Stop()) }),
        ];

    private static Seq<QueueTarget> Targets(RenderQueue queue)
        => [
            new QueueTarget.Here(),
            new QueueTarget.JobFile(QueueTarget.Jobs(queue.Output.Folder), queue.Output.Stem),
            new QueueTarget.OtherRhino(QueueTarget.Jobs(queue.Output.Folder), queue.Output.Stem),
            new QueueTarget.OtherRhino(QueueTarget.Jobs(queue.Output.Folder), queue.Output.Stem) { Quits = true },
        ];

    private static Item<QueuedRender> Entry(Menu menu, QueuedRender entry) => new(entry.Label) { Note = Conversions.Present(!entry.Active, "(off)") };

    private static IO<Unit> SunStudy(RhinoDoc doc, QueuedRender draft)
        => (from properties in use(() => doc.AnimationProperties)
            from window in IO.lift(SunWindow.Read(properties).Bind(found => found.ToFin(Fault.Of(DarkroomReason.SunStudy, doc.Name))))
            let entry = draft with { Id = Guid.CreateVersion7(), View = new RenderView.Active(), Sun = Some(window) }
            from added in RenderQueue.Of(doc).Write(new Commit<RenderQueue>($"SunStudy {entry.Label}", queue => queue.Added(entry)))
            select unit).Bracket();

    private static IO<Unit> Shown(RenderQueue queue)
        => IO.lift(() => queue.Entries.ToIterable().Iter((entry, index) => RhinoApp.WriteLine(entry.Active switch {
            true => LocalText.Of("{0}: {1}", index + 1, entry.Label).Local,
            false => LocalText.Of("{0}: {1} (off)", index + 1, entry.Label).Local,
        })));

    // --- [MODELS]

    private sealed record Menu(QueuedRender Draft, RenderQueue Queue) {
        public Option<RunAct> Act { get; init; }
    }
}
