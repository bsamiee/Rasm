using Darkroom.Interface.Picture;
using Darkroom.Interface.Cameras;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Hosting;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Interface.Views;

internal static class QueuePlanning {

    // --- [VIEWS]

    internal static View Body(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form)
        => Active(room.Run) || room.MorningWall ? QueueSession.SessionPage(room, layout, form) : Planned(room, layout, form);

    private static bool Active(RunReading run) => run.InProgress || run.Work.Exists(static work => work.Status is WorkStatus.Ready);

    private static View Planned(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        RunReading run = room.Run;
        HashMap<Guid, Seq<RenderFinding>> issues = run.Refusals;
        Seq<QueuedRender> entries = room.Queue.Entries;
        Seq<QueuedRender> chosen = entries.Filter(entry => entry.Active && !issues.ContainsKey(entry.Id)).Strict();
        Instant now = DarkroomPlugIn.Now;
        bool follows = room.Queue.Target is QueueTarget.Here or QueueTarget.OtherRhino { Quits: false } && run.OtherDocument.IsSome;
        Instant scheduled = now + QueueRun.Delay(room.Queue.Starts, now).IfNone(NodaTime.Duration.Zero);
        Option<Instant> start = follows ? run.OtherDocument.Bind(static other => other.Finish).Map(finish => Instant.Max(scheduled, finish))
            : Conversions.Present(!chosen.IsEmpty, scheduled);
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans = chosen.Map(entry => (Entry: entry, Time: run.Time(entry), Share: 1f)).Strict();
        Option<NodaTime.Duration> expected = spans.IsEmpty ? None : spans.Traverse(static span => span.Time).As()
            .Map(static times => times.Fold(NodaTime.Duration.Zero, static (total, time) => total + time));
        Option<Instant> end = from at in start from duration in expected select at + duration;
        int count = chosen.Count;
        Option<string> estimate = Conversions.Present(count is 0, DarkroomWords.Write("Views.AllOff"))
            || expected.Map(ViewRows.Span);
        View time = QueueSession.Timeline(room, form.State, spans, (room.Chosen || entries.Head).Map(static entry => entry.Id), estimate, start, end);
        bool wide = layout.Axis == PhysicalAxis.Horizontal;
        View summary = new View.Adaptive(context => {
            float minimum = 10f * context.Theme.Host.ControlHeight;
            bool sideBySide = !wide && context.Width >= minimum;
            float available = float.Max(context.Theme.Control, layout.Height - minimum);
            float mapWidth = float.Min(sideBySide ? context.Width / 2f : context.Width, available * (float)KeyPlanSnapshot.Aspect);
            View camera = new CameraPlan(room) {
                Hover = form.State.Hovered,
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(mapWidth), Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) },
            };
            return new View.Flex(sideBySide ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical,
                camera, time.Stretched(PhysicalAxis.Horizontal)) { Gap = Gap.Inner, Align = UnitPoint.Center };
        });
        IO<Unit> chooseStyle = ViewportComparison.Read(room.Document).Bind(comparison =>
            ViewRows.Chosen(room, "Views.ViewportStyle", comparison.Current, comparison.Current.Cons(comparison.Styles),
                static choice => new Item<ViewportStyleChoice>(choice.Name), choice => comparison.Apply(room, choice)));
        string styleLabel = DarkroomWords.Write("Views.ViewportStyle");
        string comparisonLabel = DarkroomWords.Write("Views.CompareStyles");
        View.Layers compareStyles = PanelLayout.Button(comparisonLabel, Some(ViewportComparison.Open(room)), Some(comparisonLabel));
        View overview = new View.Flex(PhysicalAxis.Vertical, [PanelLayout.Rule,
            summary,
            new View.Flex(PhysicalAxis.Horizontal, [
                PanelLayout.Line(styleLabel, PanelLayout.Button(room.Picture.LiveStyle.Map(static mode => mode.Name).IfNone(styleLabel), Some(chooseStyle), Some(styleLabel)))
                    .Stretched(PhysicalAxis.Horizontal),
                compareStyles with { Views = DarkroomPanes.IconFor("Compare").Map<View>(static icon => new View.Glyph(icon)).ToSeq() },
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
            .. Conversions.Present(room.View.ShowViewport && room.Picture.Frame.IsSome,
                PanelLayout.Button(DarkroomWords.Write("Views.ShowPicture"), Some(DarkroomState.Write(room.Document,
                    static view => view with { ShowViewport = false }))).Stretched(PhysicalAxis.Horizontal)).ToSeq(),
            PanelLayout.Rule]) {
            Gap = Gap.Inner,
            BoxSizing = new BoxSizing(wide ? DarkroomInterface.Fixed(205f) : Sizing.Fill, Sizing.Content),
        };
        Field<QueuedRender, RenderSize> sizes = ViewRows.SizeField(room);
        View views = ViewRows.Listed(form, ViewRows.Entries, entry => {
            Seq<RenderFinding> blocked = issues.Find(entry.Id).IfNone([]);
            Seq<Remedy> remedies = toSeq(blocked.Where(static issue => issue.Remedy.IsSome).DistinctBy(static issue => issue.Asset))
                .Choose(static finding => finding.Remedy).Strict();
            Item<QueuedRender> face = ViewRows.Entry(room, entry);
            string name = DarkroomPanes.CameraName(room, Some(entry));
            return face with {
                Name = name,
                On = blocked.IsEmpty ? Some(Row.Of(static (QueuedRender held) => held.Active) with { Control = ControlForm.Check, Name = name }) : None,
                Value = blocked.IsEmpty ? Some<Field<QueuedRender>>(sizes) : None,
                Omitted = !entry.Active || !blocked.IsEmpty,
                Reading = (blocked.IsEmpty, entry.Active) switch {
                    (true, true) => run.Time(entry).Map(ViewRows.Span),
                    (true, false) => Some(DarkroomWords.Write("Views.Off")),
                    (false, _) => Some(DarkroomWords.Write("Views.LeftOut")),
                },
                Note = blocked.IsEmpty ? entry.Series.Map(series => DarkroomWords.Write("AddView.Frames", ("count", series.Count)))
                    : blocked.Count > 1 && blocked.ForAll(static issue => issue.Asset.IsSome)
                        ? Some(DarkroomWords.Write("Check.MissingFiles", ("count", blocked.Count)))
                    : blocked.Head.Map(issue => Finding(room, issue).Name),
                Progress = blocked.Head.Map<Progress>(static finding => new Progress.Failed(finding.Reason)),
                Actions = remedies.Head.Map(first => (Command<QueuedRender>)Row.Run<QueuedRender>(remedies.Count is 1 ? first.Caption
                    : DarkroomWords.Write("Check.FindThem"), _ => remedies.MapM(static step => step.Run).Map(static _ => unit)) with {
                    Emphasis = Emphasis.Primary,
                }).ToSeq() + face.Actions,
            };
        }, PanelLayout.Thumbnails(62f, 40f) with { ScrollChosenIntoView = true },
            room.View.Entry, entry => ViewRows.Stand(room, entry));
        View.Layers compare = PanelLayout.Button(DarkroomWords.Write("Views.Compare"), Some(DarkroomState.Write(room.Document, view =>
            view.Wall is WallState.Every ? (room with { View = view }).ShutWall().View : view with { Wall = new WallState.Every(view.Wall.Seen) })));
        View title = PanelLayout.Heading(DarkroomWords.Write("Views.CountTitle"), DarkroomWords.Write(LocalText.Culture,
            "Views.Count", ("tonight", count), ("total", entries.Count)),
            compare with { Views = DarkroomPanes.IconFor("Wall").Map<View>(static icon => new View.Glyph(icon)).ToSeq() },
            PanelLayout.Button(DarkroomWords.Write("AddView.Open"), Some(ViewRows.Added(room))) with {
                Views = DarkroomPanes.IconFor("Add").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
            });
        Option<string> hint = run.Summary(DarkroomPlugIn.Zone)
            || run.SpaceShortage.Map(shortage => DarkroomWords.Write("Night.NoRoom", ("frames", shortage.MissingFrames),
                ("missing", DarkroomWords.FormatBytes(shortage.MissingBytes, LocalText.Culture))))
            || Conversions.Present(count is 0, DarkroomWords.Write("Night.NoViewOn"))
            || start.Filter(_ => follows).Map(at => end.Match(
                Some: ready => DarkroomWords.Write("Night.AfterReady", ("start", ViewRows.Clock(at)), ("ready", ViewRows.Clock(ready))),
                None: () => DarkroomWords.Write("Night.AfterStart", ("start", ViewRows.Clock(at)))))
            || run.OtherDocument.Filter(_ => follows).Map(other => DarkroomWords.Write("Run.WaitingFor", ("doc", other.DocumentName)));
        string verb = room.Queue.Target is QueueTarget.JobFile ? DarkroomWords.Write("Night.SaveJob")
            : count is 0 ? DarkroomWords.Write("Night.RenderViews")
            : run.OtherDocument.Filter(_ => follows).Map(other => DarkroomWords.Write("Night.RenderAfter", ("doc", Path.GetFileNameWithoutExtension(other.DocumentName))))
                .IfNone(() => DarkroomWords.Write(entries.Exists(entry => entry.Active
                    && issues.ContainsKey(entry.Id)) ? "Night.RenderOther" : "Night.RenderCount", ("count", count)));
        Option<IO<Unit>> render = Conversions.Present(count > 0 && !run.Findings.Found.Exists(static finding => finding.Grade is CheckGrade.Refusal && finding.Job.IsNone),
            QueueRun.Act(room.Document, new RunAct.Start(room.Queue.Target)));
        return PanelLayout.Stage(layout, title, [
            .. run.OtherDocument.Map(other => Other(other, form)).ToSeq(),
            overview, views,
            .. room.Chosen.Map(entry => CameraRows.Section(room, entry)).ToSeq(),
            .. run.Findings.Found.IsEmpty && room.View.Region.IsNone ? Seq<View>() : Seq<View>(form with { Groups = [Checks, Region] }),
            Schedule(room),
        ], [PanelLayout.Button(verb, render), .. Conversions.Present(run.CanResume,
                PanelLayout.Button(DarkroomWords.Write("Run.Resume"), Some(QueueRun.Act(room.Document, new RunAct.Resume())))).ToSeq(),
            .. Conversions.Present(run.Work.Exists(static work => work.Checkpoint.IsSome || work.Status is WorkStatus.Completed),
                PanelLayout.Button(DarkroomWords.Write("Morning.Review"), Some(QueueSession.Review(room.Document)))).ToSeq()], hint);
    }

    private static CollectionView<OtherRunSummary> Other(OtherRunSummary other, Form<DarkroomState> form) {
        Key key = DarkroomInterface.KeyOf(other.ActiveView.Id);
        Option<ItemPicture> picture = other.DocumentSerial.Map<ItemPicture>(serial => new ItemPicture.Live((serial, other.ActiveView, other.Completed), size =>
            from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial)).OnMainThread
            from states in DarkroomState.Of(doc).Read
            from state in IO.lift(states.Head.ToFin(Fault.Of(DarkroomReason.Missing, serial)))
            from image in QueueSession.RunPicture(state, other.ActiveView, state.Run.TakeOf(other.ActiveView.Id),
                state.Run.Grade(other.ActiveView, state.Looks, state.Stack)).Render(size)
            select image));
        Option<IO<Unit>> show = other.DocumentSerial.Map(QueueRun.ActivateOther);
        return new(new Bound<Seq<OtherRunSummary>>(key, other.DocumentName, Some(Seq(other)), static _ => unitIO),
            held => new Item<OtherRunSummary>(held.DocumentName) {
                Picture = picture,
                Reading = held.Finish.Map(ViewRows.Clock),
                Note = Some(DarkroomWords.Write("Night.OtherFrame", ("view", held.ActiveView.Label), ("done", held.Completed), ("total", held.Total))),
                Progress = Some<Progress>(new Progress.Running(Some((Done: held.Completed, held.Total)))),
                Actions = show.Map(run => (Command<OtherRunSummary>)Row.Run<OtherRunSummary>(DarkroomWords.Write("Night.ShowIt"), _ => run)
                    with { Emphasis = Emphasis.Primary }).ToSeq(),
            }, _ => key) {
            Arrangement = PanelLayout.Thumbnails(62f, 40f),
            Pictures = form.Pictures, Ordered = false, Removable = false,
            Activated = show.Map<Func<OtherRunSummary, IO<Unit>>>(run => _ => run),
        };
    }

    private static Group<DarkroomState> Region { get; } = new(
        Row.Change(DarkroomWords.Write("Views.AddRegion"), static (DarkroomState room) =>
            room with { Queue = room.Queue.Added(room.Now with { Id = Guid.CreateVersion7() }) }),
        Row.Change(DarkroomWords.Write("Views.ClearRegion"), static (DarkroomState room) => room with { View = room.View with { Region = None } })) {
        Shown = static room => room.View.Region.IsSome,
    };

    public static Seq<Group<DarkroomState>> Groups => [new(ViewRows.Entries), Checks, Region];

    // --- [SCHEDULE]

    internal static View Schedule(DarkroomState room) {
        QueueSettings settings = room.Run.Settings;
        bool locked = Active(room.Run);
        NoticeSettings notice = settings.Notices;
        string start = DarkroomWords.Write("Night.Start");
        LocalTime shown = room.Queue.Starts.IfNone(() => DarkroomPlugIn.Now.InZone(DarkroomPlugIn.Zone).TimeOfDay);
        Bound<LocalTime> clock = Bound.OnCommit(new Key.Named(nameof(RenderQueue.Starts)), start, shown, at => SetStart(Some(at)));
        IO<Unit> SetStart(Option<LocalTime> at) => ViewRows.Edited(room.Document, start, queue => queue with { Starts = at });
        View Preference<T>(string key, T value, Seq<T> choices, Func<T, string> label, Func<QueueSettings, T, QueueSettings> change) where T : notnull
            => locked ? PanelLayout.Line(DarkroomWords.Write(key), new View.Text(label(value)))
                : PanelLayout.Setting(DarkroomWords.Write(key), value, choices, label, next =>
                    from prior in DarkroomSettings.Stored.Read
                    from saved in DarkroomSettings.Stored.Write(prior with { Queue = change(prior.Queue, next) })
                    from refreshed in QueueInspection.Refresh(room.Document)
                    select unit);

        string place = DarkroomWords.Write("Night.RunIn");
        View target = locked ? PanelLayout.Line(place, new View.Text(PlaceText(room.Run.Work.Bind(static work => work.Data.Target).IfNone(room.Queue.Target))))
            : PanelLayout.Setting(place, room.Queue.Target, QueueTarget.All(room.Queue.Output), PlaceText,
                next => ViewRows.Edited(room.Document, place, queue => queue with { Target = next }));
        View failure = Preference("Night.OnFailure", room.Run.Work.Filter(_ => locked).Bind(static work => work.Data.Failure).IfNone(settings.Failure),
            [new TakeFailure.Skip(), new TakeFailure.Last(), new TakeFailure.Stop()],
            static failure => DarkroomWords.Write(failure switch {
                TakeFailure.Skip => "Night.Failure.Skip",
                TakeFailure.Last => "Night.Failure.Last",
                TakeFailure.Stop => "Night.Failure.Stop",
            }),
            static (held, value) => held with { Failure = value });
        View after = Preference("Night.Afterwards", settings.After,
            [None, Some<MachinePower>(new MachinePower.Sleep()), Some<MachinePower>(new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))],
            static choice => DarkroomWords.Write(choice.Map(static power => power switch {
                MachinePower.Sleep => "Night.After.Sleep",
                MachinePower.ShutDown => "Night.After.ShutDown",
            }).IfNone("Night.After.StayOn")),
            static (held, value) => held with { After = value });
        View notify = Preference("Night.Notify", notice,
            [notice with { Here = true, Phone = false }, notice with { Here = false, Phone = false },
                .. Conversions.Present(notice.Topic.IsSome, notice with { Here = true, Phone = true }).ToSeq()],
            static settings => DarkroomWords.Write(LocalText.Culture,
                settings.Phone && settings.Topic.IsSome ? "Night.Tells.Phone" : settings.Here ? "Night.Tells.Rhino" : "Night.Tells.Nobody"),
            static (held, value) => held with { Notices = value });
        return PanelLayout.Section(DarkroomWords.Write(locked ? "Night.Session" : "Night.Schedule"), [
            .. locked ? Seq<View>() : Seq(PanelLayout.Line(start, new View.Opening(
                new View.Flex(PhysicalAxis.Horizontal, new View.Text(DarkroomWords.StartText(room.Queue.Starts, LocalText.Culture)),
                    new View.Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) { Align = UnitPoint.Center },
                new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical,
                    PanelLayout.Button(DarkroomWords.Write("Night.Start.Now"), Some(SetStart(None))),
                    PanelLayout.Button(DarkroomWords.Write("Night.Midnight"), Some(SetStart(Some(LocalTime.Midnight)))),
                    new DateField<LocalTime>(clock)))))),
            target, failure, after, notify,
        ]) with {
            Behavior = Behavior.None with {
                Menu = [
                    Row.Run<Unit>(DarkroomWords.Write("Views.Settings"), _ => DarkroomSettings.Page.Show(room.Document)),
                    Row.Run<Unit>(DarkroomWords.Write("Night.Priority"), _ => Priority(room)),
                    .. Conversions.Present(!locked, (Command<Unit>)Row.Run<Unit>(DarkroomWords.Write("Night.RefreshChecks"),
                        _ => QueueInspection.Refresh(room.Document))).ToSeq(),
                ],
            },
        };
    }

    private static IO<Unit> Priority(DarkroomState room)
        => DarkroomPanel.Asked(room.Document, new Question<RenderQueue>(DarkroomWords.Write("Night.Priority"), room.Queue,
               new Group<RenderQueue>(Row.Of(static (RenderQueue queue) => queue.Priority))),
           next => ViewRows.Edited(room.Document, DarkroomWords.Write("Night.Priority"), queue => queue with { Priority = next.Priority }));

    private static Group<DarkroomState> Checks { get; } = new(
        new Items<DarkroomState, RenderFinding>(new Property<DarkroomState, Seq<RenderFinding>>(new Key.Named(nameof(Checks)),
            DarkroomWords.Write("Check.BeforeTonight"),
            static room => Some(room.Run.MissingAssets + room.Run.Findings.Found.Filter(static finding => finding.Asset.IsNone)))) {
            Ordered = false,
            Removable = false,
            Arrangement = new Arrangement.List(),
            Face = Finding,
        }) { Name = DarkroomWords.Write("Check.BeforeTonight"), Shown = static room => !room.Run.Findings.Found.IsEmpty };

    private static Item<RenderFinding> Finding(DarkroomState room, RenderFinding finding) {
        Seq<Guid> affected = finding.Asset.Bind(room.Run.Affected.Find).IfNone([]);
        Seq<string> names = room.Queue.Entries.Filter(entry => affected.Exists(id => id == entry.Id))
            .Map(entry => DarkroomPanes.CameraName(room, Some(entry)));
        bool block = (finding.Reason.AsIterable() + finding.Reason.Inner.ToSeq().AsIterable())
            .Exists(static error => !error.FoldM(static leaf => guard<Seq>(leaf is Fault<RhinoReason> fault
                && (fault.Reason == Some(RhinoReason.Unreadable) || fault.Reason == Some(RhinoReason.Mismatched)))).As().IsEmpty);
        string title = finding.Asset.Map(path =>
            DarkroomWords.Write(block ? "Check.MovedBlock" : "Check.MissingTexture", ("file", Path.GetFileName(path)))).IfNone(finding.Reason.Message);
        return new Item<RenderFinding>(title) {
            Note = names.IsEmpty ? finding.Owner.Filter(owner => !string.Equals(owner, title, StringComparison.Ordinal))
                : Some(DarkroomWords.Write("Check.InViews", ("owner", finding.Owner
                    .IfNone(finding.Reason.Message)), ("views", DarkroomWords.FormatList(names, LocalText.Culture)))),
            Actions = finding.Remedy.Map(remedy => (Command<RenderFinding>)Row.Run<RenderFinding>(
                finding.Asset.IsSome ? DarkroomWords.Write(block ? "Check.Locate" : "Check.FindIt") : remedy.Caption, _ => remedy.Run)).ToSeq()
                + Conversions.Present(!finding.Objects.IsEmpty, (Command<RenderFinding>)Row.Run<RenderFinding>(DarkroomWords.Write("Check.SelectObjects"),
                    held => IO.lift(() => ignore(room.Document.Objects.Select(held.Objects))).OnMainThread)).ToSeq(),
        };
    }

    private static string PlaceText(QueueTarget target)
        => DarkroomWords.Write(target switch {
            QueueTarget.Here => "Night.Place.Here",
            QueueTarget.OtherRhino { Quits: true } => "Night.Place.OtherQuit",
            QueueTarget.OtherRhino => "Night.Place.Other",
            QueueTarget.JobFile => "Night.Place.JobFile",
        });
}
