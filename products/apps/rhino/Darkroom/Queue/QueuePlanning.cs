using Darkroom.Cameras;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Darkroom.Styles;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Processes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueuePlanning {

    // --- [VIEWS]

    internal static View Body(Workspace workspace, (PhysicalAxis Axis, float Height) layout, Form<Workspace> form)
        => Active(workspace.Run) || workspace.MorningWall ? QueueSession.SessionPage(workspace, layout, form) : Planned(workspace, layout, form);

    private static bool Active(RunReading run) => run.InProgress || run.Work.Exists(static work => work.Status is WorkStatus.Ready);

    private static View Planned(Workspace workspace, (PhysicalAxis Axis, float Height) layout, Form<Workspace> form) {
        RunReading run = workspace.Run;
        HashMap<Guid, Seq<RenderFinding>> issues = run.Refusals;
        Seq<QueuedRender> entries = workspace.Queue.Entries;
        Seq<QueuedRender> chosen = entries.Filter(entry => entry.Active && !issues.ContainsKey(entry.Id)).Strict();
        Instant now = DarkroomPlugIn.Now;
        bool follows = workspace.Queue.Target is QueueTarget.Here or QueueTarget.OtherRhino { Quits: false } && run.OtherDocument.IsSome;
        Instant scheduled = now + QueueRun.Delay(workspace.Queue.Starts, now).IfNone(NodaTime.Duration.Zero);
        Option<Instant> start = follows ? run.OtherDocument.Bind(static other => other.Finish).Map(finish => Instant.Max(scheduled, finish))
            : Conversions.Present(!chosen.IsEmpty, scheduled);
        RunTimeline timeline = run.Timeline(chosen, now, TimelinePhase.Plan, start);
        Option<string> estimate = Conversions.Present(chosen.IsEmpty, Wording.Write(LocalText.Culture, "Views.AllOff")) || timeline.Duration.Map(ViewRows.Span);
        View time = QueueSession.Timeline(workspace, form.State, timeline, (workspace.Chosen || entries.Head).Map(static entry => entry.Id), estimate);
        bool wide = layout.Axis == PhysicalAxis.Horizontal;
        View summary = new View.Adaptive(context => {
            float minimum = 10f * context.Theme.Host.ControlHeight;
            bool sideBySide = !wide && context.Width >= minimum;
            float available = float.Max(context.Theme.Control, layout.Height - minimum);
            float mapWidth = float.Min(sideBySide ? context.Width / 2f : context.Width, available * (float)KeyPlanSnapshot.Aspect);
            View camera = new KeyPlan(workspace) {
                Hover = form.State.Hovered,
                Stations = CameraGuides.Stations(workspace, form.State),
                BoxSizing = new BoxSizing(PanelInterface.Fixed(mapWidth), Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) },
            };
            return new View.Flex(sideBySide ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical,
                camera, time.Stretched(PhysicalAxis.Horizontal)) { Gap = Gap.Inner, Align = UnitPoint.Center };
        });
        IO<ViewportComparison> editor = ViewportComparison.Read(workspace.Document);
        IO<Unit> chooseStyle = editor.Bind(comparison =>
            ViewRows.Chosen(workspace, "Views.ViewportStyle", comparison.Current, comparison.Current.Cons(comparison.List(workspace)),
                static choice => new Item<ViewportStyleChoice>(choice.Name), choice => comparison.Apply(workspace, choice)));
        string styleLabel = Wording.Write(LocalText.Culture, "Views.ViewportStyle");
        string comparisonLabel = Wording.Write(LocalText.Culture, "Views.CompareStyles");
        View.Layers compareStyles = PanelLayout.Button(comparisonLabel, Some(ViewportComparison.Open(workspace)), Some(comparisonLabel));
        View overview = new View.Flex(PhysicalAxis.Vertical, [PanelLayout.Rule,
            summary,
            new View.Flex(PhysicalAxis.Horizontal, [
                PanelLayout.Line(styleLabel, PanelLayout.Button(workspace.Picture.LiveStyle.Map(static mode => mode.Name).IfNone(styleLabel), Some(chooseStyle), Some(styleLabel)))
                    .Stretched(PhysicalAxis.Horizontal),
                compareStyles with { Views = Overlays.IconFor("Compare").Map<View>(static icon => new View.Glyph(icon)).ToSeq() },
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
            new View.Flex(PhysicalAxis.Horizontal,
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Style.Edit"), Some(editor.Bind(styles => styles.Edit(workspace, styles.Current)))),
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Style.Import"), Some(editor.Bind(styles => styles.Import(workspace))))) { Gap = Gap.Inner },
            .. Conversions.Present(workspace.View.ShowViewport && workspace.Picture.Frame.IsSome,
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Views.ShowPicture"), Some(Workspace.Write(workspace.Document,
                    static view => view with { ShowViewport = false }))).Stretched(PhysicalAxis.Horizontal)).ToSeq(),
            PanelLayout.Rule]) {
            Gap = Gap.Inner,
            BoxSizing = new BoxSizing(wide ? PanelInterface.Fixed(205f) : Sizing.Fill, Sizing.Content),
        };
        Field<QueuedRender, RenderSize> sizes = ViewRows.SizeField(workspace);
        View views = ViewRows.Listed(form, ViewRows.Entries, entry => {
            Seq<RenderFinding> blocked = issues.Find(entry.Id).IfNone([]);
            Seq<Remedy> remedies = toSeq(blocked.Where(static issue => issue.Remedy.IsSome).DistinctBy(static issue => issue.Asset))
                .Choose(static finding => finding.Remedy).Strict();
            Item<QueuedRender> face = ViewRows.Entry(workspace, entry);
            string name = Overlays.CameraName(workspace, Some(entry));
            return face with {
                Name = name,
                On = blocked.IsEmpty ? Some(Row.Of(static (QueuedRender held) => held.Active).Styled(control: ControlKind.Check) with { Name = name }) : None,
                Value = blocked.IsEmpty ? Some<Field<QueuedRender>>(sizes) : None,
                Omitted = !entry.Active || !blocked.IsEmpty,
                Reading = (blocked.IsEmpty, entry.Active) switch {
                    (true, true) => run.Time(entry).Map(ViewRows.Span),
                    (true, false) => Some(Wording.Write(LocalText.Culture, "Views.Off")),
                    (false, _) => Some(Wording.Write(LocalText.Culture, "Views.LeftOut")),
                },
                Note = blocked.IsEmpty ? entry.Series.Map(series => Wording.Write(LocalText.Culture, "AddView.Frames", ("count", series.Count)))
                    : blocked.Count > 1 && blocked.ForAll(static issue => issue.Asset.IsSome)
                        ? Some(Wording.Write(LocalText.Culture, "Check.MissingFiles", ("count", blocked.Count)))
                    : blocked.Head.Map(issue => Finding(workspace, issue).Name),
                Progress = blocked.Head.Map<Progress>(static finding => new Progress.Failed(finding.Reason)),
                Actions = remedies.Head.Map(first => (Command<QueuedRender>)Row.Run<QueuedRender>(remedies.Count is 1 ? first.Caption
                    : Wording.Write(LocalText.Culture, "Check.FindThem"), _ => remedies.MapM(static step => step.Run).Map(static _ => unit)) with {
                    Emphasis = Emphasis.Primary,
                }).ToSeq() + face.Actions,
            };
        }, PanelLayout.Thumbnails(62f, 40f) with { ScrollChosenIntoView = true },
            workspace.View.Entry, entry => ViewRows.Stand(workspace, entry));
        View.Layers compare = PanelLayout.Button(Wording.Write(LocalText.Culture, "Views.Compare"), Some(Workspace.Write(workspace.Document, view =>
            view.Wall is WallState.Every ? (workspace with { View = view }).ShutWall().View : view with { Wall = new WallState.Every(view.Wall.Seen) })));
        View title = new Heading(Wording.Write(LocalText.Culture, "Views.CountTitle")) {
            Summary = Wording.Write(LocalText.Culture, "Views.Count", ("tonight", chosen.Count), ("total", entries.Count)),
            Actions = [
                compare with { Views = Overlays.IconFor("Wall").Map<View>(static icon => new View.Glyph(icon)).ToSeq() },
                PanelLayout.Button(Wording.Write(LocalText.Culture, "AddView.Open"), Some(ViewRows.Added(workspace))) with {
                    Views = Overlays.IconFor("Add").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                },
            ],
        };
        Option<string> hint = run.Summary(DarkroomPlugIn.Zone, now)
            || run.SpaceShortage.Map(shortage => Wording.Write(LocalText.Culture, "Night.NoRoom", ("frames", shortage.MissingFrames),
                ("missing", Wording.FormatBytes(shortage.MissingBytes, LocalText.Culture))))
            || Conversions.Present(chosen.IsEmpty, Wording.Write(LocalText.Culture, "Night.NoViewOn"))
            || start.Filter(_ => follows).Map(at => timeline.Finish.Match(
                Some: ready => Wording.Write(LocalText.Culture, "Night.AfterReady", ("start", ViewRows.Clock(at)), ("ready", ViewRows.Clock(ready))),
                None: () => Wording.Write(LocalText.Culture, "Night.AfterStart", ("start", ViewRows.Clock(at)))))
            || run.OtherDocument.Filter(_ => follows).Map(other => Wording.Write(LocalText.Culture, "Run.WaitingFor", ("doc", other.DocumentName)));
        string verb = workspace.Queue.Target is QueueTarget.JobFile ? Wording.Write(LocalText.Culture, "Night.SaveJob")
            : chosen.IsEmpty ? Wording.Write(LocalText.Culture, "Night.RenderViews")
            : run.OtherDocument.Filter(_ => follows).Map(other => Wording.Write(LocalText.Culture, "Night.RenderAfter", ("doc", Path.GetFileNameWithoutExtension(other.DocumentName))))
                .IfNone(() => Wording.Write(LocalText.Culture, entries.Exists(entry => entry.Active
                    && issues.ContainsKey(entry.Id)) ? "Night.RenderOther" : "Night.RenderCount", ("count", chosen.Count)));
        Option<IO<Unit>> render = Conversions.Present(!chosen.IsEmpty && !run.Findings.Found.Exists(static finding => finding.Grade is CheckGrade.Refusal && finding.Job.IsNone),
            QueueRun.Act(workspace.Document, new RunAct.Start(workspace.Queue.Target)));
        return PanelLayout.Stage(layout, title, [
            .. run.OtherDocument.Map(other => Other(other, form)).ToSeq(),
            overview, views,
            .. workspace.Chosen.Map(entry => CameraRows.Section(workspace, entry)).ToSeq(),
            .. run.Findings.Found.IsEmpty && workspace.View.Region.IsNone ? Seq<View>() : Seq<View>(form with { Groups = [Checks, Region] }),
            Schedule(workspace),
        ], [PanelLayout.Button(verb, render), .. Conversions.Present(run.CanResume,
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Run.Resume"), Some(QueueRun.Act(workspace.Document, new RunAct.Resume())))).ToSeq(),
            .. Conversions.Present(run.Work.Exists(static work => work.Checkpoint.IsSome || work.Status is WorkStatus.Completed),
                PanelLayout.Button(Wording.Write(LocalText.Culture, "Morning.Review"), Some(QueueSession.Review(workspace.Document)))).ToSeq()], hint);
    }

    private static CollectionView<OtherRunSummary> Other(OtherRunSummary other, Form<Workspace> form) {
        Key key = PanelInterface.KeyOf(other.ActiveView.Id);
        Option<ItemPicture> picture = other.DocumentSerial.Map<ItemPicture>(serial => new ItemPicture.Live((serial, other.ActiveView, other.Completed), size =>
            from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial)).OnMainThread
            from states in Workspace.Of(doc).Read
            from state in IO.lift(states.Head.ToFin(Fault.Of(FinishingReason.Missing, serial)))
            from image in QueueSession.RunPicture(state, other.ActiveView, state.Run.TakeOf(other.ActiveView.Id),
                state.Run.Grade(other.ActiveView, state.Looks, state.Stack)).Render(size)
            select image));
        Option<IO<Unit>> show = other.DocumentSerial.Map(QueueRun.ActivateOther);
        return new(new Bound<Seq<OtherRunSummary>>(key, other.DocumentName, Some(Seq(other)), static _ => unitIO),
            held => new Item<OtherRunSummary>(held.DocumentName) {
                Reading = held.Finish.Map(ViewRows.Clock),
                Note = Some(Wording.Write(LocalText.Culture, "Night.OtherFrame", ("view", held.ActiveView.Label), ("done", held.Completed), ("total", held.Total))),
                Progress = Some<Progress>(new Progress.Running(Some((Done: held.Completed, held.Total)))),
                Actions = show.Map(run => (Command<OtherRunSummary>)Row.Run<OtherRunSummary>(Wording.Write(LocalText.Culture, "Night.ShowIt"), _ => run)
                    with { Emphasis = Emphasis.Primary }).ToSeq(),
            }.Styled(picture: picture), _ => key) {
            Arrangement = PanelLayout.Thumbnails(62f, 40f),
            Pictures = form.Pictures, Ordered = false, Removable = false,
            Activated = show.Map<Func<OtherRunSummary, IO<Unit>>>(run => _ => run),
        };
    }

    private static Group<Workspace> Region { get; } = new(
        Row.Change(Wording.Write(LocalText.Culture, "Views.AddRegion"), static (Workspace workspace) =>
            workspace with { Queue = workspace.Queue.Added(workspace.Now with { Id = Guid.CreateVersion7() }) }),
        Row.Change(Wording.Write(LocalText.Culture, "Views.ClearRegion"), static (Workspace workspace) => workspace with { View = workspace.View with { Region = None } })) {
        Shown = static workspace => workspace.View.Region.IsSome,
    };

    public static Seq<Group<Workspace>> Groups => [new(ViewRows.Entries), Checks, Region];

    // --- [SCHEDULE]

    internal static View Schedule(Workspace workspace) {
        QueueSettings settings = workspace.Run.Settings;
        bool locked = Active(workspace.Run);
        NoticeSettings notice = settings.Notices;
        string start = Wording.Write(LocalText.Culture, "Night.Start");
        LocalTime shown = workspace.Queue.Starts.IfNone(() => DarkroomPlugIn.Now.InZone(DarkroomPlugIn.Zone).TimeOfDay);
        Bound<LocalTime> clock = Bound.OnCommit(new Key.Named(nameof(RenderQueue.Starts)), start, shown, at => SetStart(Some(at)));
        IO<Unit> SetStart(Option<LocalTime> at) => ViewRows.Edited(workspace.Document, start, queue => queue with { Starts = at });
        View Preference<T>(string key, T value, Seq<T> choices, Func<T, string> label, Func<QueueSettings, T, QueueSettings> change) where T : notnull
            => locked ? PanelLayout.Line(Wording.Write(LocalText.Culture, key), new View.Text(label(value)))
                : PanelLayout.Setting(Wording.Write(LocalText.Culture, key), value, choices, label, next =>
                    from prior in PlugInSettings.Stored.Read
                    from saved in PlugInSettings.Stored.Write(prior with { Queue = change(prior.Queue, next) })
                    from refreshed in QueueInspection.Refresh(workspace.Document)
                    select unit);

        string place = Wording.Write(LocalText.Culture, "Night.RunIn");
        View target = locked ? PanelLayout.Line(place, new View.Text(PlaceText(workspace.Run.Work.Bind(static work => work.Data.Target).IfNone(workspace.Queue.Target))))
            : PanelLayout.Setting(place, workspace.Queue.Target, QueueTarget.All(workspace.Queue.Output), PlaceText,
                next => ViewRows.Edited(workspace.Document, place, queue => queue with { Target = next }));
        View failure = Preference("Night.OnFailure", workspace.Run.Work.Filter(_ => locked).Bind(static work => work.Data.Failure).IfNone(settings.Failure),
            [new JobFailure.Skip(), new JobFailure.Last(), new JobFailure.Stop()],
            static failure => Wording.Write(LocalText.Culture, failure switch {
                JobFailure.Skip => "Night.Failure.Skip",
                JobFailure.Last => "Night.Failure.Last",
                JobFailure.Stop => "Night.Failure.Stop",
            }),
            static (held, value) => held with { Failure = value });
        View after = Preference("Night.Afterwards", settings.After,
            [None, Some<MachinePower>(new MachinePower.Sleep()), Some<MachinePower>(new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))],
            static choice => Wording.Write(LocalText.Culture, choice.Map(static power => power switch {
                MachinePower.Sleep => "Night.After.Sleep",
                MachinePower.ShutDown => "Night.After.ShutDown",
            }).IfNone("Night.After.StayOn")),
            static (held, value) => held with { After = value });
        View notify = Preference("Night.Notify", notice,
            [notice with { Here = true, Phone = false }, notice with { Here = false, Phone = false },
                .. Conversions.Present(notice.Topic.IsSome, notice with { Here = true, Phone = true }).ToSeq()],
            static settings => Wording.Write(LocalText.Culture,
                settings.Phone && settings.Topic.IsSome ? "Night.Tells.Phone" : settings.Here ? "Night.Tells.Rhino" : "Night.Tells.Nobody"),
            static (held, value) => held with { Notices = value });
        return PanelLayout.Section(Wording.Write(LocalText.Culture, locked ? "Night.Session" : "Night.Schedule"), [
            .. locked ? Seq<View>() : Seq(PanelLayout.Line(start, new View.Opening(
                new View.Flex(PhysicalAxis.Horizontal, new View.Text(Wording.StartText(workspace.Queue.Starts, LocalText.Culture)),
                    new View.Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) { Align = UnitPoint.Center },
                new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical,
                    PanelLayout.Button(Wording.Write(LocalText.Culture, "Night.Start.Now"), Some(SetStart(None))),
                    PanelLayout.Button(Wording.Write(LocalText.Culture, "Night.Midnight"), Some(SetStart(Some(LocalTime.Midnight)))),
                    new DateField<LocalTime>(clock)))))),
            target, failure, after, notify,
        ]) with {
            Behavior = Behavior.None with {
                Menu = [
                    Row.Run<Unit>(Wording.Write(LocalText.Culture, "Views.Settings"), _ => PlugInSettings.Page.Show(workspace.Document)),
                    Row.Run<Unit>(Wording.Write(LocalText.Culture, "Night.Priority"), _ => FinishingPanel.Interface.Ask(workspace.Document, new Question<RenderQueue>(Wording.Write(LocalText.Culture, "Night.Priority"), workspace.Queue,
                               new Group<RenderQueue>(Row.Of(static (RenderQueue queue) => queue.Priority))),
                           next => ViewRows.Edited(workspace.Document, Wording.Write(LocalText.Culture, "Night.Priority"), queue => queue with { Priority = next.Priority }))),
                    .. Conversions.Present(!locked, (Command<Unit>)Row.Run<Unit>(Wording.Write(LocalText.Culture, "Night.RefreshChecks"),
                        _ => QueueInspection.Refresh(workspace.Document))).ToSeq(),
                ],
            },
        };
    }

    private static Group<Workspace> Checks { get; } = new(
        new Items<Workspace, RenderFinding>(new Property<Workspace, Seq<RenderFinding>>(new Key.Named(nameof(Checks)),
            Wording.Write(LocalText.Culture, "Check.BeforeTonight"),
            static workspace => Some(workspace.Run.MissingAssets + workspace.Run.Findings.Found.Filter(static finding => finding.Asset.IsNone)))) {
            Ordered = false,
            Removable = false,
            Face = Finding,
        }.Styled(arrangement: new Arrangement.List())) { Name = Wording.Write(LocalText.Culture, "Check.BeforeTonight"), Shown = static workspace => !workspace.Run.Findings.Found.IsEmpty };

    private static Item<RenderFinding> Finding(Workspace workspace, RenderFinding finding) {
        Seq<Guid> affected = finding.Asset.Bind(workspace.Run.Affected.Find).IfNone([]);
        Seq<string> names = workspace.Queue.Entries.Filter(entry => affected.Exists(id => id == entry.Id))
            .Map(entry => Overlays.CameraName(workspace, Some(entry)));
        bool block = (finding.Reason.AsIterable() + finding.Reason.Inner.ToSeq().AsIterable())
            .Exists(static error => !error.FoldM(static leaf => guard<Seq>(leaf is Fault<RhinoReason> fault
                && (fault.Reason == Some(RhinoReason.Unreadable) || fault.Reason == Some(RhinoReason.Mismatched)))).As().IsEmpty);
        string title = finding.Asset.Map(path =>
            Wording.Write(LocalText.Culture, block ? "Check.MovedBlock" : "Check.MissingTexture", ("file", Path.GetFileName(path)))).IfNone(finding.Reason.Message);
        return new Item<RenderFinding>(title) {
            Note = names.IsEmpty ? finding.Owner.Filter(owner => !string.Equals(owner, title, StringComparison.Ordinal))
                : Some(Wording.Write(LocalText.Culture, "Check.InViews", ("owner", finding.Owner
                    .IfNone(finding.Reason.Message)), ("views", Wording.FormatList(names, LocalText.Culture)))),
            Actions = finding.Remedy.Map(remedy => (Command<RenderFinding>)Row.Run<RenderFinding>(
                finding.Asset.IsSome ? Wording.Write(LocalText.Culture, block ? "Check.Locate" : "Check.FindIt") : remedy.Caption, _ => remedy.Run)).ToSeq()
                + Conversions.Present(!finding.Objects.IsEmpty, (Command<RenderFinding>)Row.Run<RenderFinding>(Wording.Write(LocalText.Culture, "Check.SelectObjects"),
                    held => IO.lift(() => ignore(workspace.Document.Objects.Select(held.Objects))).OnMainThread)).ToSeq(),
        };
    }

    private static string PlaceText(QueueTarget target)
        => Wording.Write(LocalText.Culture, target switch {
            QueueTarget.Here => "Night.Place.Here",
            QueueTarget.OtherRhino { Quits: true } => "Night.Place.OtherQuit",
            QueueTarget.OtherRhino => "Night.Place.Other",
            QueueTarget.JobFile => "Night.Place.JobFile",
        });
}
