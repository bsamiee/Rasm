using Darkroom.Cameras;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Output.Delivery;
using Darkroom.Pictures;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino;

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueSession {

    // --- [NIGHT]

    public static Items<Workspace, QueuedRender> RunEntries { get; } = ViewRows.Entries with {
        Member = new Property<Workspace, Seq<QueuedRender>>(new Key.Named(nameof(RunEntries)), Wording.Write(LocalText.Culture, "Queue.Title"),
            static workspace => Some(workspace.Run.Entries)),
        Selected = new Field<Workspace, Option<Key>>(new Property<Workspace, Option<Key>>(new Key.Named("Rendering"), Wording.Write(LocalText.Culture, "Queue.Title"),
            static workspace => Some(workspace.Run.Rendering.Map(PanelInterface.KeyOf)))),
        Weight = Some<Func<Workspace, QueuedRender, float>>(static (_, entry) => entry.Frames),
        Face = static (workspace, entry) => SessionRow(workspace, entry),
        Activated = Some(ViewRows.Select),
        Added = None,
        Ordered = false,
        Renamed = None,
    };

    internal static View.Flex Bar(Workspace workspace, QueuedRender entry, Sizing width, Fraction share, Option<Guid> chosen) {
        bool selected = chosen == Some(entry.Id);
        bool failed = (workspace.Run.InProgress || workspace.ShowsResults) && workspace.Run.Skipped(entry.Id).IsSome;
        ColorValue color = failed ? new ColorValue.Hue(HueRole.Failed) : PanelInterface.Inked(selected ? Fraction.MaxValue : Fraction.Create(0.55f));
        string name = Overlays.CameraName(workspace, Some(entry));
        string time = workspace.Run.Time(entry).Map(ViewRows.Span).IfNone(static () => Wording.Write(LocalText.Culture, "Views.NoTime"));
        return new(PhysicalAxis.Horizontal, new View.Layers {
            Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Fills = Seq<Paint>(color) })]) },
            Width = new Sizing.Share(share), Height = Sizing.Fill,
        }) {
            Key = PanelInterface.KeyOf(entry.Id), Align = UnitPoint.Leading,
            Width = width, Height = Sizing.Fill,
            Behavior = Behavior.None with {
                Interaction = new Interaction.Press(_ => workspace.Run.InProgress ? ViewRows.Select(workspace, entry) : ViewRows.Stand(workspace, entry)),
                Help = PanelLayout.Note($"{name} · {time}"),
            },
            Accessibility = new() { Role = AccessibilityRole.Button, Label = name, Help = time },
            Style = new(StyleRole.Well) {
                Rules = new([(StyleRole.Well, new ViewStyle {
                Fills = Seq<Paint>(PanelInterface.Inked(Fraction.Create(0.12f))),
                Strokes = selected ? Seq(new Stroke(new ColorValue.Ink(Ink.Strong))) : Seq<Stroke>(),
            })]),
            },
        };
    }

    internal static View Timeline(Workspace workspace, Snapshot<Workspace> state,
        RunTimeline timeline, Option<Guid> chosen, Option<string> estimate) {
        Option<Guid> focus = state.Hovered.Bind(ViewRows.EntryId).Filter(id => timeline.Rows.Exists(row => row.Entry.Id == id)) || chosen;
        Seq<View> bars = timeline.Rows.Map<View>(row => Bar(workspace, row.Entry, new Sizing.Grow(Factor.Clamped(timeline.Weight(row))),
            Fraction.Clamped(row.Share), focus));
        string caption = Wording.Write(LocalText.Culture, workspace.Run.InProgress ? "Run.Queue" : "Views.RenderTime");
        Option<string> measure = timeline.Duration.IsSome || timeline.Rows.IsEmpty ? None
            : Some(Wording.Write(LocalText.Culture, "Files.FrameCount", ("count", timeline.Rows.Sum(static row => (long)row.Work))));
        Option<string> status = estimate || Conversions.Present(timeline.Finish.IsNone && !timeline.Rows.IsEmpty, Wording.Write(LocalText.Culture, "Queue.NoEstimate"));
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(caption) { Role = TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
                .. status.Map<View>(PanelLayout.Note).ToSeq(),
            ]) { Align = UnitPoint.Leading },
            new View.Flex(PhysicalAxis.Horizontal, bars) {
                Gap = new StyleLength(2f), Width = Sizing.Fill, Height = new Sizing.Fixed(new StyleLength { Controls = 0.25f }),
            },
            .. measure.Map<View>(PanelLayout.Note).ToSeq(),
            .. timeline.Opens.Map(_ => ViewTimeline.Clock(timeline, DarkroomPlugIn.Zone, state.Format.Culture)).ToSeq(),
        ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
    }

    internal static View SessionPage(Workspace workspace, (PhysicalAxis Axis, float Height) layout, Form<Workspace> form) {
        RunReading run = workspace.Run;
        bool results = workspace.ShowsResults;
        bool scheduled = !results && run.Waiting;
        Instant now = DarkroomPlugIn.Now;
        Seq<QueuedRender> entries = results ? workspace.Proofs : run.Entries;
        RunTimeline timeline = run.Timeline(entries, now, results ? TimelinePhase.Finished : TimelinePhase.Run);
        HashSet<Guid> available = results ? toHashSet(workspace.FinishedPrints.Map(static entry => entry.Id)) : [];
        HashSet<Guid> selected = available.Except(workspace.View.LeftOut);
        int saved = entries.Count(entry => results ? available.Contains(entry.Id)
            : run.JobOf(entry.Id).Exists(static job => job.Job.Saved >= job.Job.Frames));
        string title = Wording.Write(LocalText.Culture, results ? "Results.Title" : run.Paused ? "Run.Paused" : scheduled ? "Run.Queued" : "Queue.Title");
        string summary = Wording.Write(LocalText.Culture, results ? "Results.Ready" : run.Delivering ? "Run.Publishing" : "Run.Saved",
            ("done", saved), ("total", entries.Count));
        Option<NodaTime.Duration> elapsed = from first in timeline.Started from last in timeline.CompletedAt where last >= first select last - first;
        Option<string> estimate = results ? elapsed.Map(ViewRows.Span)
            : timeline.Remaining.Map(left => Wording.Write(LocalText.Culture, "Run.Left", ("span", ViewRows.Span(left))));
        HashMap<Guid, DeliverySize> sizes = workspace.Delivery.Plan.Map(plan => toHashMap(plan.Files.OfType<PlannedFile.Print>()
            .GroupBy(static file => file.View).Select(static group => (group.Key, DeliverySize.Of(toSeq(group)))))).IfNone([]);
        Seq<DeliverySize> quoted = toSeq(selected).Choose(sizes.Find).Strict();
        Option<string> figure = results ? Some(selected.IsEmpty ? Wording.Write(LocalText.Culture, "Results.None")
            : quoted.Count == selected.Count ? FileRows.SizeText(Monoid.combine(quoted))
            : Wording.Write(LocalText.Culture, "Results.Selected", ("count", selected.Count)))
            : run.Share.Map(static share => LocalText.Culture.Figure(share, "P0"));
        IO<Unit> Toggle(QueuedRender entry) => when(available.Contains(entry.Id), Workspace.Write(workspace.Document,
            view => view with { LeftOut = view.LeftOut.SymmetricExcept([entry.Id]) })).As();
        View list = ViewRows.Listed(form, results ? SheetEntries : RunEntries, entry => SessionRow(workspace, entry, sizes.Find(entry.Id), timeline.Due.Find(entry.Id)),
            PanelLayout.Thumbnails(70f, 48f), results ? Option<Guid>.None : workspace.View.Entry || run.Rendering,
            results ? Toggle : entry => ViewRows.Select(workspace, entry), results ? Some<Func<QueuedRender, IO<Unit>>>(entry => OpenPrint(workspace, entry)) : None);
        bool clear = !selected.IsEmpty && selected.Count == available.Count;
        View prints = results ? PanelLayout.Section(Wording.Write(LocalText.Culture, "Files.Prints"), [list], [
            PanelLayout.Button(Wording.Write(LocalText.Culture, clear ? "Results.Clear" : "Results.All"),
                Conversions.Present(!available.IsEmpty, Workspace.Write(workspace.Document, view => view with {
                    LeftOut = clear ? view.LeftOut.Union(available) : view.LeftOut.Except(available),
                })).ToFin(Wording.Reason(LocalText.Culture, "Refusal.Results.Unfinished")))]) : list;
        View heading = new Heading(title) { Summary = summary, Actions = figure.Map<View>(value => new View.Text(value) { Role = results ? TypeRole.Title : TypeRole.Figure }).ToSeq() };
        Seq<View> controls = results ? [
            PanelLayout.Button(selected.IsEmpty ? Wording.Write(LocalText.Culture, "Files.Choose")
                : Wording.Write(LocalText.Culture, "Results.Deliver", ("count", selected.Count)),
                Conversions.Present(!selected.IsEmpty, FinishingPanel.Page(workspace, PanelInterface.Files, view => view with { DeliveryRun = run.Work.Map(static work => work.Id) })).ToFin(Wording.Reason(LocalText.Culture, "Refusal.Results.Unchosen"))),
            .. Conversions.Present(!run.Failed.IsEmpty, PanelLayout.Button(Wording.Write(LocalText.Culture, "Results.RetryCount", ("count", run.Failed.Count)),
                QueueRun.Retry(workspace.Document, run.Failed.Map(static entry => entry.Id)))).ToSeq(),
            PanelLayout.Button(Wording.Write(LocalText.Culture, "Results.Close"), FinishingPanel.Page(workspace, PanelInterface.Views)),
        ] : [
            .. Conversions.Present(run.CanControlRenderer && !run.Delivering, PanelLayout.Button(Wording.Write(LocalText.Culture, run.Paused ? "Run.Resume" : "Run.Pause"),
                run.Paused ? QueueRun.Resume(workspace.Document) : QueueRun.Pause(workspace.Document))).ToSeq(),
            .. Conversions.Present(run.CanResume && !run.Paused, PanelLayout.Button(Wording.Write(LocalText.Culture, "Run.Resume"),
                QueueRun.Resume(workspace.Document))).ToSeq(),
            PanelLayout.Button(Wording.Write(LocalText.Culture, "Run.Stop"), QueueRun.Stop(workspace.Document)),
        ];
        Option<string> hint = results ? Conversions.Present(selected.IsEmpty, Wording.Write(LocalText.Culture,
            available.IsEmpty ? "Results.NoSaved" : "Results.Choose")) : scheduled ? run.Summary(DarkroomPlugIn.Zone, LocalText.Culture)
            : Conversions.Present(!run.Delivering, Wording.Write(LocalText.Culture,
                !run.CanControlRenderer ? "Run.PauseThere" : run.Paused ? "Run.Held" : run.CanPause ? "Run.PauseHonest" : "Run.PauseRestart"));
        return PanelLayout.Stage(layout, heading, [
            new View.Flex(PhysicalAxis.Vertical, PanelLayout.Rule, Timeline(workspace, form.State, timeline, run.Rendering, estimate)) {
                Width = layout.Axis == PhysicalAxis.Horizontal ? PanelInterface.Fixed(210f) : Sizing.Fill,
            },
            prints, .. results ? Seq<View>() : Seq(QueuePlanning.Schedule(workspace, form.State.Format)),
        ], controls, hint);
    }

    private static Item<QueuedRender> SessionRow(Workspace workspace, QueuedRender entry, Option<DeliverySize> bytes = default,
        Option<(Option<Instant> Start, Option<Instant> Finish)> due = default) {
        RunReading run = workspace.Run;
        Option<ViewJob> job = run.JobOf(entry.Id);
        bool results = workspace.ShowsResults;
        bool available = results && IsPrint(workspace, entry);
        int frames = job.Map(static held => held.Job.Saved).IfNone(0);
        bool active = run.Rendering == Some(entry.Id);
        Fin<EffectChain> grade = run.Grade(entry, workspace.Looks, workspace.Grade.Stack);
        Option<string> failure = run.Skipped(entry.Id)
            || Conversions.Present(results && !available && frames is not 0, Wording.Write(LocalText.Culture, "Results.Missing"))
            || (results && available ? grade.Match(Succ: static _ => None,
                Fail: static error => Some(error.Message)) : None);
        Option<string> savedAt = job.Bind(static held => held.FinishedAt).Map(at => Wording.Write(LocalText.Culture,
            job.Exists(static held => held.Job.Failure.IsSome) ? "Results.SecondTry" : "Run.RowSaved", ("clock", ViewRows.Clock(at))));
        string PrintDetails() {
            string size = ViewSettings.Named(entry.Size, workspace.Picture.Prints.Find(entry.Id).Map(static kept => kept.Camera));
            return savedAt.Map(time => Wording.Write(LocalText.Culture, "Results.PrintDetails", ("size", size), ("clock", time))).IfNone(size);
        }

        Option<string> makers = job.Map(static held => held.Makers).Filter(static made => made.Exists(static row => !string.Equals(row.Host, Environment.MachineName, StringComparison.OrdinalIgnoreCase)))
            .Map(static made => Wording.FormatList(made.Map(static row => Wording.Write(LocalText.Culture, "Run.MadeBy", ("count", row.Frames), ("machine", row.Host))), LocalText.Culture));
        string retry = results ? Wording.Write(LocalText.Culture, "Results.Retry") : Wording.Write(LocalText.Culture, "Run.RetryLast");
        return new Item<QueuedRender>(entry.Label) {
            Omitted = results && (!available || workspace.View.LeftOut.Contains(entry.Id)),
            On = Conversions.Present(results && available, Row.Of(static (QueuedRender held) => held.Active).Styled(control: ControlKind.Check) with {
                Name = entry.Label,
            }),
            Reading = available ? bytes.Filter(static amount => amount.Count > 0).Map(FileRows.SizeText)
                : failure.Map(static _ => Wording.Write(LocalText.Culture, "Views.LeftOut"))
                    || (!results ? savedAt || due.Bind(static time => time.Finish)
                        .Map(at => Wording.Write(LocalText.Culture, "Run.RowAbout", ("clock", ViewRows.Clock(at)))) : None),
            Note = Conversions.Present(string.Join(" · ", (failure.Map(reason => job.Filter(static held => held.LeftOut.IsSome).Bind(static held => held.EndedAt)
                        .Map(at => Wording.Write(LocalText.Culture, "Run.Reason", ("reason", reason), ("clock", ViewRows.Clock(at)))).IfNone(reason))
                || Conversions.Present(available && frames < entry.Frames, Wording.Write(LocalText.Culture, "Run.Saved", ("done", frames), ("total", entry.Frames)))
                || (results ? Some(available ? PrintDetails() : Wording.Write(LocalText.Culture, "Results.Unfinished"))
                          : (active, entry.Frames) switch {
                              (true, > 1) => Some(Wording.Write(LocalText.Culture, "Run.RowFrame",
                                  ("current", run.Position.Map(static frame => (long)frame.To() + 1).IfNone(frames + 1L)), ("total", entry.Frames))),
                              (true, _) => run.CurrentRender.Map(held => Wording.Write(LocalText.Culture, "Run.Elapsed", ("span", ViewRows.Span(held.Elapsed)))),
                              _ => run.Wait(entry.Id, DarkroomPlugIn.Zone, LocalText.Culture)
                                  .Map(wait => due.Bind(static time => time.Start).Map(at => Wording.Write(LocalText.Culture, "Run.RowStarts", ("wait", wait), ("clock", ViewRows.Clock(at)))).IfNone(wait))
                                  || run.Time(entry).Filter(_ => frames == entry.Frames).Map(ViewRows.Span),
                          })).ToSeq() + job.Bind(static held => held.Omitted).ToSeq() + makers.ToSeq())),
            Progress = failure.Map<Progress>(static reason => new Progress.Failed(Error.New(reason))) || run.Of(entry.Id),
            Actions = [
                .. Conversions.Present(results && available, (Command<QueuedRender>)Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Results.Open"),
                    held => OpenPrint(workspace, held))).ToSeq(),
                .. Conversions.Present(run.CanRetry(entry.Id), (Command<QueuedRender>)Row.Run<QueuedRender>(retry,
                    held => QueueRun.Retry(workspace.Document, held.Id)) with { Emphasis = Emphasis.Primary }).ToSeq(),
                .. Conversions.Present(!results && run.CanMove(entry.Id), (Command<QueuedRender>)Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Run.MoveToFront"),
                    held => QueueRun.MoveToFront(workspace.Document, held.Id))).ToSeq(),
                .. Conversions.Present(!results && run.CanCancel(entry.Id), (Command<QueuedRender>)Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Run.CancelView"),
                    held => QueueRun.Cancel(workspace.Document, held.Id))).ToSeq(),
            ],
        }.Styled(picture: RunPicture(workspace, entry, grade));
    }

    internal static IO<Unit> Review(RhinoDoc doc)
        => from panel in FinishingPanel.Interface.Show(doc, expand: true)
           from opened in panel.Arrange(static layout => layout with { Tool = PanelInterface.Views })
           from shown in Workspace.Write(doc, static view => view with { Tool = Some<PictureTool>(new PictureTool.Results()) })
           select unit;

    // --- [WALL]

    public static Items<Workspace, QueuedRender> SheetEntries { get; } = ViewRows.Entries
        .Styled(arrangement: new Arrangement.Gallery { Tile = new Sizing.Fixed(new StyleLength(320f)), FillOdd = false, Spacing = Some(new StyleLength(20f)) }) with {
        Member = new Property<Workspace, Seq<QueuedRender>>(new Key.Named("Prints"), Wording.Write(LocalText.Culture, "Results.Title"), static workspace => Some(
            workspace.ShowsResults ? workspace.Proofs.Map(entry => IsPrint(workspace, entry) ? entry with { Active = !workspace.View.LeftOut.Contains(entry.Id) } : entry) : workspace.Queue.Entries)) {
            Write = Some<Func<Workspace, Seq<QueuedRender>, Fin<Workspace>>>(static (workspace, prints) => workspace.ShowsResults
                ? workspace with { View = workspace.View.Kept(toHashSet(workspace.FinishedPrints.Map(static entry => entry.Id)), prints) } : workspace),
        },
        Selected = new Field<Workspace, Option<Key>>(new Property<Workspace, Option<Key>>(new Key.Named("PrintTarget"),
            Wording.Write(LocalText.Culture, "Results.Title"),
            static workspace => Some(workspace.View.Held<PictureTool.Sheet>().Bind(static sheet => sheet.Target).Map(PanelInterface.KeyOf))) {
            Write = Some<Func<Workspace, Option<Key>, Fin<Workspace>>>(static (workspace, key) => key.Traverse(PanelInterface.IdOf).As().Map(id => workspace.ShowsResults
                ? id.Filter(key => workspace.FinishedPrints.Exists(print => print.Id == key)).Fold(workspace, static (held,
                    entry) => held with { View = held.View with { LeftOut = held.View.LeftOut.SymmetricExcept([entry]) } })
                : workspace with { View = workspace.View with { Tool = workspace.View.Tool.Map(tool => tool is PictureTool.Sheet every ? every with { Target = every.Target == id ? None : id } : tool) } })),
        }),
        Face = SheetRow,
        Added = None,
        Activated = Some<Func<Workspace, QueuedRender, IO<Unit>>>(static (workspace, entry) => workspace.ShowsResults
            ? OpenPrint(workspace, entry) : ViewRows.Stand(workspace, entry) >> FinishingPanel.Page(workspace, PanelInterface.Picture)),
        Renamed = None,
        Ordered = false,
    };

    public static Group<Workspace> Sheet(Snapshot<Workspace> snapshot, SessionView session, SolvedTheme theme)
        => new(snapshot.Targets.Head.Map(workspace => {
            int count = SheetEntries.Member.Read(workspace).Map(static entries => entries.Count).IfNone(0);
            float height = session.Stage.Active.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
            float available = float.Max(theme.Control, height - (workspace.ShowsResults ? 88f : 148f));
            return Seq<Row<Workspace>>(
                new Display<Workspace, View>((held, _) => Some(SheetHeader(held))),
                SheetEntries.Styled(arrangement: new Arrangement.Gallery {
                    FillOdd = false,
                    Tile = new Sizing.Fixed(new StyleLength { Controls = 5f }),
                    Spacing = Some(new StyleLength(count > 20 ? 8f : 20f)),
                    Fit = Conversions.Present(count <= 24, (Height: new StyleLength(available),
                        Aspect: Factor.Clamped(1080f / 735f), Caption: new StyleLength(30f))),
                }));
        }).IfNone([]));

    private static View SheetHeader(Workspace workspace) {
        string title = Wording.Write(LocalText.Culture, workspace.ShowsResults ? "Results.Title" : "Views.Compare");
        string selected = Wording.Write(LocalText.Culture, "Results.Selected", ("count", workspace.FinishedPrints.Count(entry => !workspace.View.LeftOut.Contains(entry.Id))));
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(title) { Role = TypeRole.Title },
            (workspace.ShowsResults ? (View)PanelLayout.Note(selected) : new View.Layers()).Stretched(PhysicalAxis.Horizontal),
            PanelLayout.Button(Wording.Write(LocalText.Culture, "Results.Close"), workspace.Write(static live => live.CloseSheet()))) {
            Align = UnitPoint.Center,
        }.Stretched(PhysicalAxis.Horizontal);
    }

    private static Item<QueuedRender> SheetRow(Workspace workspace, QueuedRender entry)
        => workspace.ShowsResults ? SessionRow(workspace, entry) : ViewRows.Proof(workspace, entry) with {
            Note = Conversions.Present(workspace.View.Held<PictureTool.Sheet>().Exists(sheet => sheet.Target == Some(entry.Id)), Wording.Write(LocalText.Culture, "Sheet.PickLook"))
                || entry.Look.Map(id => workspace.Looks.FindStack(id).Map(look => Wording.Write(LocalText.Culture, "Sheet.Wears",
                        ("look", look.DisplayName(LocalText.Culture))))
                    .IfNone(static () => Wording.Write(LocalText.Culture, "Views.UnavailableLook"))),
        };

    private static bool IsPrint(Workspace workspace, QueuedRender entry)
        => workspace.Run.HasKept(entry.Id);

    private static Option<int> SelectedMoment(Workspace workspace, QueuedRender entry)
        => workspace.View.Entry.Filter(id => id == entry.Id).Map(_ => workspace.View.Moment);

    internal static ItemPicture.Live RunPicture(Workspace workspace, QueuedRender entry, Fin<EffectChain> grade) {
        Option<KeptGeneration> print = SelectedMoment(workspace, entry).Bind(at => workspace.Run.Generation(entry.Id, at)) || workspace.Run.AvailablePrints.Find(entry.Id);
        bool live = workspace.Run.Rendering == Some(entry.Id) && workspace.Picture.Frame.IsSome && workspace.Picture.Active.Exists(render => render.Id == workspace.Picture.SourceId);
        return new((entry, print, grade, workspace.Run.Work.Map(static work => work.Id), LiveRevision: live ? workspace.Picture.Revision : SolvedMatter.Returns), size =>
            live ? RenderPicture.Frame(workspace, grade, size)
                : IO.lift(grade).Bind(stack => RenderPicture.Entry(workspace, entry, print.Map(static kept => kept.Moment.To()).IfNone(0), IO.pure(print), Some(stack), size)));
    }

    private static IO<Unit> OpenPrint(Workspace workspace, QueuedRender entry)
        => CameraNavigation.Navigate(workspace.Document,
            from kept in SelectedMoment(workspace, entry).Traverse(moment => ViewRows.Printed(workspace, entry.Id, moment).Bind(ViewRows.LocatedPrint)).As()
                    .Bind(selected => selected.Flatten().Match(Some: value => IO.pure(Some(value)), None: () =>
                        ViewRows.LocatedPrint(workspace.Run.AvailablePrints.Find(entry.Id))))
            from stored in IO.lift(kept.ToFin(Fault.Of(FinishingReason.Missing, entry.Label)))
            from grade in IO.lift(workspace.Run.Grade(entry, workspace.Looks, workspace.Grade.Stack))
            from stood in stored.Camera.Traverse(held => ViewRows.Land(workspace.Document, held, workspace.Picture.Viewer.Map(static viewer => viewer.Viewport))).As()
            from shown in FinishingPanel.Page(workspace, PanelInterface.Views, view => ViewRows.Located(workspace, view, entry, stored.Kept.Moment.To(), Some((stored.Kept, grade))) with {
                ShowViewport = false,
                Plain = false,
                Preview = None,
            })
            select unit);
}
