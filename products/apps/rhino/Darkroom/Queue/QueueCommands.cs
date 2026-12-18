using System.Globalization;
using Darkroom.Looks;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.DocObjects;

namespace Darkroom.Queue;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class QueueCommands {
    public static CommandDefinition Queue { get; } = new("DarkroomQueue", new CommandInput.Document(static run => Queued(run.Document)));

    public static CommandDefinition RenderJob { get; } = new("DarkroomRenderJob", new CommandInput.Document(QueueRun.Job));

    public static Seq<CommandDefinition> All { get; } = [Queue, RenderJob];

    // --- [STAGES]

    private static IO<Unit> Queued(RhinoDoc doc)
        => from menu in Reload(doc, QueuedRender.Of(new RenderView.Active()))
           from shown in Shown(menu.Queue)
           from looks in LookLibrary.Of(doc).Read
           from act in new Stages<Menu, RunAct>(menu, static _ =>
                   Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Queue.Prompt"), new ValueRequest<Unit>(new Domain<Unit>.Any()),
                       static _ => IO.fail<StageStep<Menu, RunAct>>(Errors.Cancelled)) with {
                       Accepts = new() { Nothing = Some(new NothingEntry<StageStep<Menu, RunAct>>(None, IO.fail<StageStep<Menu, RunAct>>(Errors.Cancelled))) },
                   }) {
               Properties = [
                   Property.Of(static (Menu menu) => menu.Draft.Label,
                       static (menu, label) => menu with { Draft = menu.Draft with { Name = Conversions.Present(label) } }) with {
                       Name = nameof(QueuedRender.Name), Domain = static _ => new Domain<string>.Text(new TextRules()),
                   },
                   Property.Of(static (Menu menu) => menu.Draft.Overscan),
                   Property.Of(static (Menu menu) => menu.Draft.Region),
                   Property.Of(static (Menu menu) => menu.Draft.Clay).Mapped(static clay => clay.IsSome,
                       static enabled => Conversions.Present(enabled, new Clay())),
                   Property.Of(static (Menu menu) => menu.Draft.Clay, static clay => clay.Albedo),
                   Property.Of(static (Menu menu) => menu.Draft.Clay, static clay => clay.Roughness),
               ],
               Commands = Commands(doc, looks.Head.IfNone(LookLibrary.Empty)),
               Changed = (menu, commit) => Changed(doc, menu, commit),
               Executed = menu => Refreshed(doc, menu.Draft),
           }.Ask(doc).Map(static chosen => Some(chosen))
               | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<RunAct>.None))
           from acted in act.Traverse(chosen => QueueRun.Act(doc, chosen)).As()
           select unit;

    private static IO<StageStep<Menu, RunAct>> Changed(RhinoDoc doc, Menu menu, Commit<Menu> commit)
        => IO.lift(commit.Change(menu)).Bind(next => next.Act.Match(
               Some: static act => IO.pure<StageStep<Menu, RunAct>>(new StageStep<Menu, RunAct>.Done(act)),
               None: () =>
                   from written in when(next.Queue.Entries != menu.Queue.Entries,
                       RenderQueue.Of(doc).Write(new Commit<RenderQueue>(DarkroomWords.Undo(menu.Queue, next.Queue, None, nameof(RenderQueue)), queue =>
                           Fault.Unless(queue.Entries == menu.Queue.Entries, RhinoReason.Mismatched, nameof(RenderQueue))
                               .Map(_ => queue with { Entries = next.Queue.Entries })))).As()
                   from refreshed in Refreshed(doc, next.Draft)
                   select refreshed));

    private static IO<Menu> Reload(RhinoDoc doc, QueuedRender draft)
        => from queue in RenderQueue.Read(doc)
           from reading in QueueRun.Reading.Read(doc)
           select new Menu(draft, queue, reading.Entries.Filter(entry => reading.CanRetry(entry.Id)).Strict());

    private static IO<StageStep<Menu, RunAct>> Refreshed(RhinoDoc doc, QueuedRender draft)
        => from menu in Reload(doc, draft)
           from shown in Shown(menu.Queue)
           select (StageStep<Menu, RunAct>)new StageStep<Menu, RunAct>.Next(menu) { Undoable = false };

    // --- [COMMANDS]

    private static Seq<Command<Menu>> Commands(RhinoDoc doc, LookLibrary looks)
        => [
            Row.Choose<Menu, Option<Guid>>(nameof(QueuedRender.Look), _ => [None, .. looks.Stacks.Map(static look => Some(look.Id))],
                static (menu, id) => menu with { Draft = menu.Draft with { Look = id } }) with {
                Face = (_, id) => new Item<Option<Guid>>(id.Bind(looks.Find).Map(static look => look.Name).IfNone("Document")),
            },
            Row.Choose<Menu, RenderSize>(nameof(QueuedRender.Size), static menu => menu.Queue.Sizes,
                static (menu, size) => menu with { Draft = menu.Draft with { Size = size } }) with {
                Face = static (_, size) => new Item<RenderSize>(size switch {
                    RenderSize.Viewport => nameof(RenderSize.Viewport),
                    RenderSize.Fixed { Pixels: var pixels } => string.Create(CultureInfo.InvariantCulture, $"{pixels.Width}x{pixels.Height}"),
                }),
            },
            Row.Choose<Menu, RenderView>("Add", static menu => menu.Queue.Offered,
                    static (menu, view) => menu with { Queue = menu.Queue.Added(Selected(menu, view) with { Id = Guid.CreateVersion7() }) }) with {
                Face = static (menu, view) => new Item<RenderView>((menu.Draft with { View = view }).Label),
            },
            Row.Choose<Menu, RenderView>(nameof(QueuedRender.View), static menu => menu.Queue.Offered,
                static (menu, view) => menu with { Draft = Selected(menu, view) }) with {
                Face = static (menu, view) => new Item<RenderView>((menu.Draft with { View = view, Name = None }).Label),
            },
            Row.Choose<Menu, QueuedRender>("Edit", static menu => menu.Queue.Entries,
                static (menu, entry) => menu with { Draft = entry }) with { Face = Entry },
            Row.Change<Menu>("Save", static menu => menu with { Queue = menu.Queue.Replaced(menu.Draft) }),
            Row.Choose<Menu, QueuedRender>("Remove", static menu => menu.Queue.Entries,
                static (menu, entry) => menu with { Queue = menu.Queue.Removed(entry.Id) }) with { Face = Entry },
            Row.Choose<Menu, QueuedRender>("Switch", static menu => menu.Queue.Entries,
                static (menu, entry) => menu with { Queue = menu.Queue.Replaced(entry with { Active = !entry.Active }) }) with { Face = Entry },
            Row.Choose<Menu, QueuedRender>("Duplicate", static menu => menu.Queue.Entries,
                static (menu, entry) => menu with { Queue = menu.Queue.Duplicated(entry.Id) }) with { Face = Entry },
            .. Enum.GetValues<AnimationProperties.CaptureTypes>().Where(static kind => kind is not AnimationProperties.CaptureTypes.None)
                .Select(kind => Row.Run<Menu>(kind.ToString(), menu => RenderQueue.AddedAnimation(doc, kind, menu.Draft))),
            Row.Run<Menu>("Preflight", menu => QueueRun.Preflight(doc, menu.Queue).Bind(found =>
                found.Found.IsEmpty ? CommandRun.Tell(DarkroomWords.Write("Night.RenderCount", ("count", menu.Queue.Entries.Count(static entry => entry.Active))))
                    : found.Found.IterM(finding => CommandRun.Tell(finding.Reason.Message)))),
            Row.Change<Menu>(nameof(RunAct.Now), static menu => menu with { Act = Some<RunAct>(new RunAct.Now(menu.Draft)) }),
            Row.Choose<Menu, QueueTarget>(nameof(RunAct.Start), static menu => QueueTarget.All(menu.Queue.Output),
                static (menu, target) => menu with { Act = Some<RunAct>(new RunAct.Start(target)) }) with {
                Face = static (_, target) => new Item<QueueTarget>(target switch {
                    QueueTarget.Here => nameof(QueueTarget.Here),
                    QueueTarget.JobFile => nameof(QueueTarget.JobFile),
                    QueueTarget.OtherRhino { Quits: true } => "Handoff",
                    QueueTarget.OtherRhino => nameof(QueueTarget.OtherRhino),
                }),
            },
            Row.Change<Menu>(nameof(RunAct.Pause), static menu => menu with { Act = Some<RunAct>(new RunAct.Pause()) }),
            Row.Change<Menu>(nameof(RunAct.Continue), static menu => menu with { Act = Some<RunAct>(new RunAct.Continue()) }),
            Row.Change<Menu>(nameof(RunAct.Resume), static menu => menu with { Act = Some<RunAct>(new RunAct.Resume()) }),
            Row.Choose<Menu, QueuedRender>(nameof(RunAct.Retry), static menu => menu.Retryable,
                static (menu, entry) => menu with { Act = Some<RunAct>(new RunAct.Retry(entry.Id)) }) with { Face = Entry },
            Row.Change<Menu>(nameof(RunAct.Stop), static menu => menu with { Act = Some<RunAct>(new RunAct.Stop()) }),
        ];

    private static QueuedRender Selected(Menu menu, RenderView view)
        => menu.Draft with { View = view, SourceId = menu.Queue.Sources.Find(source => source.View == view).Bind(static source => source.Id) };

    private static Item<QueuedRender> Entry(Menu menu, QueuedRender entry) => new(entry.Active ? entry.Label : DarkroomWords.Write(LocalText.Culture, "Views.Disabled", ("view", entry.Label)));

    private static IO<Unit> Shown(RenderQueue queue)
        => IO.lift(() => queue.Entries.ToIterable().Iter((entry, index) => RhinoApp.WriteLine(DarkroomWords.Write(LocalText.Culture, "Views.Listed",
            ("index", index + 1), ("view", entry.Active ? entry.Label : DarkroomWords.Write(LocalText.Culture, "Views.Disabled", ("view", entry.Label))))))).OnMainThread;

    // --- [MODELS]

    private sealed record Menu(QueuedRender Draft, RenderQueue Queue, Seq<QueuedRender> Retryable) {
        public Option<RunAct> Act { get; init; }
    }
}
