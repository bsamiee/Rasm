using System.ComponentModel;
using System.Globalization;
using Darkroom.Looks;
using Darkroom.Pictures;
using NodaTime;
using NodaTime.Text;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class QueueCommands {
    private sealed record Menu(QueuedRender Draft, ViewList Queue, RunReading Run) {
        public Option<Func<RhinoDoc, IO<Unit>>> Act { get; init; }

        [Description("Camera of the draft as it is framed")]
        public Option<CameraView> Camera { get; init; }
        public Option<System.Drawing.Size> Pixels => ViewSettings.PixelsOf(Draft.Size, Camera);
    }

    public static CommandDefinition Queue { get; } = new("DarkroomQueue", static run => Queued(run.Document));

    // --- [STAGES]

    private static IO<Unit> Queued(RhinoDoc doc)
        => from menu in Reload(doc, None)
           from shown in Shown(menu.Queue)
           from looks in LookLibrary.Read(doc)
           from quality in RenderQuality.Of(doc)
           from environments in Contents.Rows<RenderEnvironment>(doc)
           from act in new Stages<Menu, Func<RhinoDoc, IO<Unit>>>(menu, static _ =>
                   Prompt.Choose(Wording.Write(LocalText.Culture, "Queue.Prompt"), IO.fail<Next<Menu, Func<RhinoDoc, IO<Unit>>>>(Errors.Cancelled))) {
               Properties = _ => [
                   Property.Of(static (Menu menu) => menu.Draft.Label,
                       static (menu, label) => menu with { Draft = menu.Draft with { Name = Conversions.Present(label) } }) with {
                       Name = nameof(QueuedRender.Name), Domain = static _ => new Domain<string>.Text(new TextRules()),
                   },
                   Property.Of(static (Menu menu) => menu.Draft.Overscan),
                   Property.Of(static (Menu menu) => menu.Draft.Region) with {
                       Domain = static menu => new Domain<Option<RenderRegion>>.Offered(
                           Seq<Option<RenderRegion>>(None, RenderRegion.ActionFrame, RenderRegion.TitleFrame, menu.Draft.Region).Distinct()) { Open = true },
                   },
                   .. (QueuedRender.Stated(static entry => entry.Clay, new Clay()) + QueuedRender.Stated(static entry => entry.Quality, quality))
                       .Map(static setting => setting.Under(Property.Of(static (Menu menu) => menu.Draft))),
                   Typed(Property.Of(static (Menu menu) => menu.Draft.Sun), LocalDateTimePattern.VariablePrecisionIso, DarkroomPlugIn.Today.At(new LocalTime(14, 30))),
                   Typed(Property.Of(static (Menu menu) => menu.Queue.Starts), LocalTimePattern.CreateWithInvariantCulture("HH:mm"), new LocalTime(22, 30)),
                   Property.Of(static (Menu menu) => menu.Queue.Priority),
               ],
               Rows = [.. Settings(menu, looks, environments), .. Commands(doc)],
               Changed = (menu, commit) => Changed(doc, menu, commit),
               Executed = menu => Refreshed(doc, menu.Draft),
           }.Ask(doc).Map(static chosen => Some(chosen))
               | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<Func<RhinoDoc, IO<Unit>>>.None))
           from acted in act.Traverse(chosen => chosen(doc)).As()
           select unit;

    private static IO<Next<Menu, Func<RhinoDoc, IO<Unit>>>> Changed(RhinoDoc doc, Menu menu, Commit<Menu> commit)
        => IO.lift(commit.Change(menu)).Bind(next => next.Act.Match(
               Some: static act => IO.pure(Next.Done<Menu, Func<RhinoDoc, IO<Unit>>>(act)),
               None: () => when((next.Queue.Entries, next.Queue.Starts, next.Queue.Priority) != (menu.Queue.Entries, menu.Queue.Starts, menu.Queue.Priority),
                       ViewList.Of(doc).Write(new Commit<ViewList>(Wording.Undo(menu.Queue, next.Queue, None, nameof(ViewList)), queue =>
                           Fault.Unless(queue.Entries == menu.Queue.Entries, RhinoReason.Mismatched, nameof(ViewList))
                               .Map(_ => queue with { Entries = next.Queue.Entries, Starts = next.Queue.Starts, Priority = next.Queue.Priority })))).As()
                   >> Refreshed(doc, next.Draft)));

    [Description("A value typed as text. One that cannot be read is refused with an example of how to write it")]
    private static Property<Menu, string> Typed<T>(Property<Menu, Option<T>> member, IPattern<T> pattern, T example) where T : notnull
        => member.Mapped(held => Conversions.Unset(held.Map(pattern.Format)),
            text => Conversions.Present(text).Traverse(typed => pattern.Parse(typed) is { Success: true } parsed ? Fin.Succ(parsed.Value)
                : Wording.Example(pattern.Format(example), Fault.Of(RhinoReason.Invalid, typed))).As(),
            Some<Func<Menu, Domain<string>>>(static _ => new Domain<string>.Text(new TextRules())));

    private static IO<Menu> Reload(RhinoDoc doc, Option<QueuedRender> draft)
        => from queue in ViewList.Read(doc)
           from reading in QueueRun.Reading.Read(doc)
           let entry = draft.IfNone(() => queue.Draft(RenderView.Active))
           from camera in QueuePlan.Recover(entry.Camera(doc).Map(Some), static _ => Option<CameraView>.None)
           select new Menu(entry, queue, reading) { Camera = camera };

    private static IO<Next<Menu, Func<RhinoDoc, IO<Unit>>>> Refreshed(RhinoDoc doc, QueuedRender draft)
        => from menu in Reload(doc, Some(draft))
           from shown in Shown(menu.Queue)
           select Next.Loop<Menu, Func<RhinoDoc, IO<Unit>>>(menu);

    // --- [COMMANDS]

    private static Seq<Row<Menu>> Settings(Menu menu, LookLibrary looks, Seq<RenderContent> environments) {
        StateScope<Menu, QueuedRender> draft = StateScope.Of(Property.Of(static (Menu held) => held.Draft));
        StateScope<Menu, System.Drawing.Size> pixels = new(static held => held.Pixels) {
            Write = Some<Func<Menu, System.Drawing.Size, Fin<Menu>>>(static (held, size) => held with { Draft = held.Draft with { Size = new RenderSize(size) } }),
        };
        StateScope<Menu, (QueuedRender Entry, CameraView Camera)> framed = new(static held => held.Camera.Map(camera => (held.Draft, camera))) {
            Write = Some<Func<Menu, (QueuedRender Entry, CameraView Camera), Fin<Menu>>>(static (held, next) => held with { Draft = next.Entry, Camera = next.Camera }),
        };
        return [
            ViewSettings.Look(looks).Under(draft), ViewSettings.Environment(environments).Under(draft),
            ViewSettings.Sizes(menu.Queue.Sizes, static _ => None).Under(draft), .. ViewSettings.Sides.Map(side => side.Under(pixels)),
            ViewSettings.Subject(None).Under(draft), .. ViewSettings.Framing.Map(setting => setting.Under(framed)),
            Row.Change<Menu>("SourceFraming", static held => held with { Draft = held.Draft with { Framing = None } }) with { Shown = static held => held.Draft.Framing.IsSome },
            Row.Choose<Menu, FrameRatio>("Format", static _ => FrameRatio.Formats, static (held, ratio) => held.Pixels.ToFin(Fault.Of(RhinoReason.Unavailable, held.Draft.Label))
                    .Map(size => held.Draft.InFormats(size, ratio)).Map(copies => held with {
                        Queue = held.Queue.Entries.Exists(entry => entry.Id == held.Draft.Id) ? held.Queue.Inserted(held.Draft.Id, copies)
                            : held.Queue.Added(copies.Map(static copy => copy with { Id = Guid.CreateVersion7() })),
                    })) with {
                Face = static (_, ratio) => new Item<FrameRatio>(ratio is FrameRatio.Proportion { Wide: var wide, Tall: var tall }
                    ? string.Create(CultureInfo.InvariantCulture, $"{wide}x{tall}") : ratio.Title(CultureInfo.InvariantCulture)),
            },
        ];
    }

    private static Seq<Command<Menu>> Commands(RhinoDoc doc)
        => [
            Row.Choose<Menu, RenderView>("Add", static menu => menu.Queue.Offered,
                    static (menu, view) => menu with { Queue = menu.Queue.Added(Selected(menu, view) with { Id = Guid.CreateVersion7() }) }) with {
                Face = static (menu, view) => new Item<RenderView>((menu.Draft with { View = view }).Label),
            },
            Row.Choose<Menu, RenderView>(nameof(QueuedRender.View), static menu => menu.Queue.Offered,
                static (menu, view) => menu with { Draft = Selected(menu, view) }) with {
                Face = static (menu, view) => new Item<RenderView>((menu.Draft with { View = view, Name = None }).Label),
            },
            EntryCommand("Edit", static (menu, entry) => menu with { Draft = entry }),
            Row.Change<Menu>("Save", static menu => menu with { Queue = menu.Queue.Replaced(menu.Draft) }),
            EntryCommand("Remove", static (menu, entry) => menu with { Queue = menu.Queue.Removed(entry.Id) }),
            EntryCommand("On", static (menu, entry) => menu with { Queue = menu.Queue.Replaced(entry with { Active = true }) }),
            EntryCommand("Off", static (menu, entry) => menu with { Queue = menu.Queue.Replaced(entry with { Active = false }) }),
            EntryCommand("Duplicate", static (menu, entry) => menu with { Queue = menu.Queue.Duplicated(entry.Id) }),
            .. Enum.GetValues<AnimationProperties.CaptureTypes>().Where(static kind => kind is not AnimationProperties.CaptureTypes.None)
                .Select(kind => Row.Run<Menu>(kind.ToString(), menu => ViewList.AddedAnimation(doc, kind, menu.Draft).Map(unit))),
            Row.Run<Menu>("Check", menu => QueueChecks.Preflight(doc, menu.Queue).Bind(found =>
                found.IsEmpty ? Notice.Tell(Wording.Write(LocalText.Culture, "Queue.RenderCount", ("count", menu.Queue.Entries.Count(static entry => entry.Active))))
                    : found.IterM(static finding => Notice.Tell(finding.Reason.Message)))),
            Ending("RenderView", static (doc, menu) => RenderPreview.Render(doc, menu.Draft)),
            Row.Choose<Menu, QueueTarget>(nameof(QueueRun.Start), static menu => QueueTarget.All(menu.Queue.Output),
                static (menu, target) => menu with { Act = Some<Func<RhinoDoc, IO<Unit>>>(doc => QueueRun.Start(doc, target)) }) with {
                Face = static (_, target) => new Item<QueueTarget>(target switch {
                    QueueTarget.Here => nameof(QueueTarget.Here),
                    QueueTarget.JobFile => "OtherFolder",
                    QueueTarget.OtherRhino { Quits: true } => "OtherRhinoQuitThis",
                    QueueTarget.OtherRhino => nameof(QueueTarget.OtherRhino),
                }),
            },
            Ending(nameof(QueueRun.Pause), static (doc, _) => QueueRun.Pause(doc)),
            Ending(nameof(QueueRun.RenderFolder), static (doc, _) => QueueRun.RenderFolder(doc)),
            Ending(nameof(QueueRun.Resume), static (doc, _) => QueueRun.Resume(doc)),
            Ending(nameof(QueueRun.Retry), static (doc, menu) => menu.Run.Failed switch {
                [] => Notice.Tell(Wording.Write(LocalText.Culture, "Queue.NoneFailed")),
                var failed => QueueRun.Retry(doc, failed.Map(static entry => entry.Id)),
            }),
            Acting("RetryView", static menu => menu.Run.Failed, static (doc, entry) => QueueRun.Retry(doc, entry)),
            Acting(nameof(QueueRun.MoveToFront), static menu => menu.Run.Entries.Filter(entry => menu.Run.CanMove(entry.Id)), QueueRun.MoveToFront),
            Acting(nameof(QueueRun.Cancel), static menu => menu.Run.Entries.Filter(entry => menu.Run.CanCancel(entry.Id)), QueueRun.Cancel),
            Acting(nameof(QueueRun.UseEarlier), static menu => menu.Queue.Entries.Filter(entry => entry.Frames is 1 && menu.Run.Kept.ContainsKey(entry.Id)), QueueRun.UseEarlier),
            Ending(nameof(QueueRun.Stop), static (doc, _) => QueueRun.Stop(doc)),
        ];

    private static Command<Menu> Ending(string name, Func<RhinoDoc, Menu, IO<Unit>> act)
        => Row.Change<Menu>(name, menu => menu with { Act = Some<Func<RhinoDoc, IO<Unit>>>(doc => act(doc, menu)) });

    private static Command<Menu> Acting(string name, Func<Menu, Seq<QueuedRender>> offered, Func<RhinoDoc, Guid, IO<Unit>> act)
        => Row.Choose<Menu, QueuedRender>(name, menu => offered(menu).Strict(),
            (menu, entry) => menu with { Act = Some<Func<RhinoDoc, IO<Unit>>>(doc => act(doc, entry.Id)) }) with { Face = static (_, entry) => new(EntryTitle(entry)) };

    private static QueuedRender Selected(Menu menu, RenderView view)
        => menu.Draft with { View = view, SourceId = menu.Queue.Sources.Find(source => source.View == view).Bind(static source => source.Id) };

    private static Command<Menu> EntryCommand(string name, Func<Menu, QueuedRender, Menu> edit)
        => Row.Choose<Menu, QueuedRender>(name, static menu => menu.Queue.Entries, (menu, entry) => edit(menu, entry)) with { Face = static (_, entry) => new(EntryTitle(entry)) };

    private static string EntryTitle(QueuedRender entry) => entry.Active ? entry.Label : Wording.Write(LocalText.Culture, "Views.Disabled", ("view", entry.Label));

    private static IO<Unit> Shown(ViewList queue)
        => IO.lift(() => queue.Entries.ToIterable().Iter((entry, index) => RhinoApp.WriteLine(Wording.Write(LocalText.Culture, "Views.Listed",
            ("index", index + 1), ("view", EntryTitle(entry)))))).OnMainThread;
}
