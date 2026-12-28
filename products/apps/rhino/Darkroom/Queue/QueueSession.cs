using Darkroom.Cameras;
using Darkroom.Filmstrips;
using Darkroom.Output.Delivery;
using Darkroom.Pictures;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Storage.Records;
using Rhino;

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueSession {

    // --- [NIGHT]

    public static Items<Workspace, QueuedRender> NightEntries { get; } = ViewRows.Entries with {
        Member = new Property<Workspace, Seq<QueuedRender>>(new Key.Named(nameof(NightEntries)), Wording.Write(LocalText.Culture, "Night.Title"),
            static workspace => Some(workspace.Run.Entries)),
        Selected = new Field<Workspace, Option<Key>>(new Property<Workspace, Option<Key>>(new Key.Named("Rendering"), Wording.Write(LocalText.Culture, "Night.Title"),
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
        bool failed = (workspace.Run.InProgress || workspace.MorningWall) && workspace.Run.Skipped(entry.Id).IsSome;
        ColorValue color = failed ? new ColorValue.Hue(PaletteHue.Failed) : PanelInterface.Inked(selected ? Fraction.MaxValue : Fraction.Create(0.55f));
        string name = Overlays.CameraName(workspace, Some(entry));
        string time = workspace.Run.Time(entry).Map(ViewRows.Span).IfNone(static () => Wording.Write(LocalText.Culture, "Views.NoTime"));
        return new(PhysicalAxis.Horizontal, new View.Layers {
            Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Fills = Seq<Material>(new Material.Solid(color)) })]) },
            BoxSizing = new BoxSizing(new Sizing.Share(share), Sizing.Fill),
        }) {
            Key = PanelInterface.KeyOf(entry.Id), Align = UnitPoint.Leading,
            BoxSizing = new BoxSizing(width, Sizing.Fill),
            Behavior = Behavior.None with {
                Part = new Part.Press(_ => workspace.Run.InProgress ? ViewRows.Select(workspace, entry) : ViewRows.Stand(workspace, entry)),
                Help = PanelLayout.Note($"{name} · {time}"),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = name, Help = time },
            Style = new(StyleRole.Well) {
                Rules = new([(StyleRole.Well, new ViewStyle {
                Fills = Seq<Material>(new Material.Solid(PanelInterface.Inked(Fraction.Create(0.12f)))),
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
        Option<string> status = estimate || Conversions.Present(timeline.Finish.IsNone && !timeline.Rows.IsEmpty, Wording.Write(LocalText.Culture, "Night.NoEstimate"));
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(caption) { Role = TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
                .. status.Map<View>(PanelLayout.Note).ToSeq(),
            ]) { Align = UnitPoint.Leading },
            new View.Flex(PhysicalAxis.Horizontal, bars) {
                Style = PanelLayout.Spacing(2f), BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Controls(0.25f))),
            },
            .. measure.Map<View>(PanelLayout.Note).ToSeq(),
            .. timeline.Opens.Map(_ => ViewTimeline.Clock(timeline, DarkroomPlugIn.Zone, state.Format.Culture)).ToSeq(),
        ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
    }

    internal static View SessionPage(Workspace workspace, (PhysicalAxis Axis, float Height) layout, Form<Workspace> form) {
        RunReading run = workspace.Run;
        bool morning = workspace.MorningWall;
        bool scheduled = !morning && run.Work.Exists(static work => work.Status is WorkStatus.Ready);
        Instant now = DarkroomPlugIn.Now;
        Seq<QueuedRender> entries = morning ? workspace.Proofs : run.Entries;
        RunTimeline timeline = run.Timeline(entries, now, morning ? TimelinePhase.Morning : TimelinePhase.Run);
        HashSet<Guid> available = morning ? toHashSet(workspace.MorningPrints.Map(static entry => entry.Id)) : [];
        HashSet<Guid> selected = available.Except(workspace.View.LeftOut);
        int saved = entries.Count(entry => morning ? available.Contains(entry.Id)
            : run.TakeOf(entry.Id).Exists(take => take.Frames.Count == entry.Frames && take.SkippedAt.IsNone));
        string title = Wording.Write(LocalText.Culture, morning ? "Morning.Title" : run.Paused ? "Run.Paused" : scheduled ? "Run.Queued" : "Night.Title");
        string summary = Wording.Write(LocalText.Culture, morning ? "Morning.Ready" : run.Delivering ? "Run.Publishing" : "Run.Saved",
            ("done", saved), ("total", entries.Count));
        Option<NodaTime.Duration> elapsed = from first in timeline.Started from last in timeline.CompletedAt where last >= first select last - first;
        Option<string> estimate = morning ? elapsed.Map(ViewRows.Span)
            : timeline.Remaining.Map(left => Wording.Write(LocalText.Culture, "Run.Left", ("span", ViewRows.Span(left))));
        HashMap<Guid, DeliverySize> sizes = workspace.Delivery.Plan.Map(plan => toHashMap(plan.Files.OfType<PlannedFile.Print>()
            .GroupBy(static file => file.View).Select(static group => (group.Key, DeliverySize.Of(toSeq(group)))))).IfNone([]);
        Seq<DeliverySize> quoted = toSeq(selected).Choose(sizes.Find).Strict();
        Option<string> figure = morning ? Some(selected.IsEmpty ? Wording.Write(LocalText.Culture, "Morning.None")
            : quoted.Count == selected.Count ? FileRows.SizeText(Monoid.combine(quoted))
            : Wording.Write(LocalText.Culture, "Morning.Selected", ("count", selected.Count)))
            : run.Estimate.Filter(static estimate => estimate.Total > 0).Map(static estimate => (double)estimate.Completed / estimate.Total)
                .Map(share => share.ToString("P0", LocalText.Culture));
        IO<Unit> Toggle(QueuedRender entry) => when(available.Contains(entry.Id), Workspace.Write(workspace.Document,
            view => view with { LeftOut = view.LeftOut.SymmetricExcept([entry.Id]) })).As();
        View list = ViewRows.Listed(form, morning ? WallEntries : NightEntries, entry => SessionRow(workspace, entry, sizes.Find(entry.Id), timeline.Due.Find(entry.Id)),
            PanelLayout.Thumbnails(70f, 48f), morning ? Option<Guid>.None : workspace.View.Entry || run.Rendering,
            morning ? Toggle : entry => ViewRows.Select(workspace, entry), morning ? Some<Func<QueuedRender, IO<Unit>>>(entry => OpenPrint(workspace, entry)) : None);
        bool clear = !selected.IsEmpty && selected.Count == available.Count;
        View prints = morning ? PanelLayout.Section(Wording.Write(LocalText.Culture, "Files.Prints"), [list],
            Some<View>(PanelLayout.Button(Wording.Write(LocalText.Culture, clear ? "Morning.Clear" : "Morning.All"),
                Conversions.Present(!available.IsEmpty, Workspace.Write(workspace.Document, view => view with {
                    LeftOut = clear ? view.LeftOut.Union(available) : view.LeftOut.Except(available),
                }))))) : list;
        View heading = PanelLayout.Heading(title, summary, figure.Map<View>(value => new View.Text(value) { Role = morning ? TypeRole.Title : TypeRole.Figure }).ToSeq());
        Seq<View> controls = morning ? [
            PanelLayout.Button(selected.IsEmpty ? Wording.Write(LocalText.Culture, "Files.Choose")
                : Wording.Write(LocalText.Culture, "Morning.Deliver", ("count", selected.Count)),
                Conversions.Present(!selected.IsEmpty, FinishingPanel.Page(workspace, PanelInterface.Files, view => view with { DeliveryRun = run.Work.Map(static work => work.Id) }))),
            PanelLayout.Button(Wording.Write(LocalText.Culture, "Morning.Close"), Some(FinishingPanel.Page(workspace, PanelInterface.Views))),
        ] : [
            .. Conversions.Present(run.CanControlRenderer && !run.Delivering, PanelLayout.Button(Wording.Write(LocalText.Culture, run.Paused ? "Run.Resume" : "Run.Pause"),
                Some(QueueRun.Act(workspace.Document, run.Paused ? new RunAct.Continue() : new RunAct.Pause())))).ToSeq(),
            PanelLayout.Button(Wording.Write(LocalText.Culture, "Run.Stop"), Some(QueueRun.Act(workspace.Document, new RunAct.Stop()))),
        ];
        Option<string> hint = morning ? Conversions.Present(selected.IsEmpty, Wording.Write(LocalText.Culture,
            available.IsEmpty ? "Morning.NoSaved" : "Morning.Choose")) : scheduled ? run.Summary(DarkroomPlugIn.Zone, now)
            : Conversions.Present(!run.Delivering, Wording.Write(LocalText.Culture,
                !run.CanControlRenderer ? "Run.PauseThere" : run.Paused ? "Run.Held" : run.CanPause ? "Run.PauseHonest" : "Run.PauseRestart"));
        return PanelLayout.Stage(layout, heading, [
            new View.Flex(PhysicalAxis.Vertical, PanelLayout.Rule, Timeline(workspace, form.State, timeline, run.Rendering, estimate)) {
                BoxSizing = new BoxSizing(layout.Axis == PhysicalAxis.Horizontal ? PanelInterface.Fixed(210f) : Sizing.Fill, Sizing.Content),
            },
            prints, .. morning ? Seq<View>() : Seq(QueuePlanning.Schedule(workspace)),
        ], controls, hint);
    }

    private static Item<QueuedRender> SessionRow(Workspace workspace, QueuedRender entry, Option<DeliverySize> bytes = default,
        Option<(Option<Instant> Start, Option<Instant> Finish)> due = default) {
        RunReading run = workspace.Run;
        Option<TakeProgress> take = run.TakeOf(entry.Id);
        bool morning = workspace.MorningWall;
        bool available = morning && IsPrint(workspace, entry);
        int frames = take.Map(static progress => progress.Frames.Count).IfNone(0);
        bool active = run.Rendering == Some(entry.Id);
        bool retrying = run.Retrying.Exists(ids => ids.Contains(entry.Id));
        bool deferred = run.Running && !active && frames < entry.Frames && run.Skipped(entry.Id).IsNone
            && run.Work.Bind(static work => work.Data.Failure).IfNone(run.Settings.Failure) is TakeFailure.Last
            && take.Exists(static progress => progress.PriorFailure.IsSome);
        Fin<EffectChain> grade = run.Grade(entry, workspace.Looks, workspace.Stack);
        Option<string> failure = run.Skipped(entry.Id)
            || Conversions.Present(morning && !available && frames is not 0, Wording.Write(LocalText.Culture, "Morning.Missing"))
            || (morning && available ? grade.Match(Succ: static _ => None,
                Fail: static error => Some(error.Message)) : None);
        Option<string> savedAt = take.Bind(static progress => progress.FinishedAt).Map(at => Wording.Write(LocalText.Culture,
            take.Exists(static held => held.PriorFailure.IsSome) ? "Morning.SecondTry" : "Run.RowSaved", ("clock", ViewRows.Clock(at))));
        string PrintDetails() {
            string size = ViewRows.SizeOf(entry.Size, workspace.Picture.Prints.Find(entry.Id).Map(static kept => kept.Camera));
            return savedAt.Map(time => Wording.Write(LocalText.Culture, "Morning.PrintDetails", ("size", size), ("clock", time))).IfNone(size);
        }

        string retry = morning ? Wording.Write(LocalText.Culture, "Morning.Retry") : Wording.Write(LocalText.Culture, "Run.RetryLast");
        return new Item<QueuedRender>(entry.Label) {
            Picture = RunPicture(workspace, entry, take, grade),
            Omitted = morning && (!available || workspace.View.LeftOut.Contains(entry.Id)),
            On = Conversions.Present(morning && available, Row.Of(static (QueuedRender held) => held.Active) with {
                Control = ControlForm.Check,
                Name = entry.Label,
            }),
            Reading = available ? bytes.Filter(static amount => amount.Count > 0).Map(FileRows.SizeText)
                : failure.Map(static _ => Wording.Write(LocalText.Culture, "Views.LeftOut"))
                    || (!morning ? savedAt || due.Bind(static time => time.Finish)
                        .Map(at => Wording.Write(LocalText.Culture, "Run.RowAbout", ("clock", ViewRows.Clock(at)))) : None),
            Note = Conversions.Present(retrying || deferred, Wording.Write(LocalText.Culture, "Run.RetryQueued"))
                || failure.Map(reason => take.Bind(static held => held.SkippedAt)
                        .Map(at => Wording.Write(LocalText.Culture, "Run.Reason", ("reason", reason), ("clock", ViewRows.Clock(at)))).IfNone(reason))
                || Conversions.Present(available && frames < entry.Frames, Wording.Write(LocalText.Culture, "Run.Saved", ("done", frames), ("total", entry.Frames)))
                || (morning ? Some(available ? PrintDetails() : Wording.Write(LocalText.Culture, "Morning.Unfinished"))
                          : (active, entry.Frames) switch {
                              (true, > 1) => Some(Wording.Write(LocalText.Culture, "Run.RowFrame",
                                  ("current", run.Position.Map(static frame => (long)frame.To() + 1).IfNone(frames + 1L)), ("total", entry.Frames))),
                              (true, _) => run.CurrentRender.Map(held => Wording.Write(LocalText.Culture, "Run.Elapsed", ("span", ViewRows.Span(held.Elapsed)))),
                              _ => due.Bind(static time => time.Start).Map(at => Wording.Write(LocalText.Culture, "Run.RowStarts", ("clock", ViewRows.Clock(at))))
                                  || run.Time(entry).Filter(_ => frames == entry.Frames).Map(ViewRows.Span),
                          }),
            Progress = failure.Map<Progress>(static reason => new Progress.Failed(Error.New(reason))) || run.Of(entry.Id),
            Actions = [
                .. Conversions.Present(morning && available, (Command<QueuedRender>)Row.Run<QueuedRender>(Wording.Write(LocalText.Culture, "Morning.Open"),
                    held => OpenPrint(workspace, held))).ToSeq(),
                .. Conversions.Present(!retrying && run.CanRetry(entry.Id), (Command<QueuedRender>)Row.Run<QueuedRender>(retry,
                    held => QueueRun.Act(workspace.Document, new RunAct.Retry(held.Id))) with { Emphasis = Emphasis.Primary }).ToSeq(),
            ],
        };
    }

    internal static IO<Unit> Review(RhinoDoc doc)
        => from panel in FinishingPanel.Interface.Show(doc, expand: true)
           from opened in panel.Session.Show(state => state with { Layout = state.Layout with { Tool = PanelInterface.Views } })
           from wall in Workspace.Write(doc, static view => view with { Wall = new WallState.Morning(view.Wall.Seen) })
           select unit;

    // --- [WALL]

    public static Items<Workspace, QueuedRender> WallEntries { get; } = ViewRows.Entries with {
        Member = new Property<Workspace, Seq<QueuedRender>>(new Key.Named("Prints"), Wording.Write(LocalText.Culture, "Morning.Title"), static workspace => Some(
            workspace.MorningWall ? workspace.Proofs.Map(entry => IsPrint(workspace, entry) ? entry with { Active = !workspace.View.LeftOut.Contains(entry.Id) } : entry) : workspace.Queue.Entries)) {
            Write = Some<Func<Workspace, Seq<QueuedRender>, Fin<Workspace>>>(static (workspace, prints) => workspace.MorningWall
                ? workspace with { View = workspace.View.Kept(toHashSet(workspace.MorningPrints.Map(static entry => entry.Id)), prints) } : workspace),
        },
        Selected = new Field<Workspace, Option<Key>>(new Property<Workspace, Option<Key>>(new Key.Named("PrintTarget"),
            Wording.Write(LocalText.Culture, "Morning.Title"),
            static workspace => Some(workspace.View.Wall is WallState.Every { Target: var target } ? target.Map(PanelInterface.KeyOf) : None)) {
            Write = Some<Func<Workspace, Option<Key>, Fin<Workspace>>>(static (workspace, key) => key.Traverse(PanelInterface.IdOf).As().Map(id => workspace.MorningWall
                ? id.Filter(key => workspace.MorningPrints.Exists(print => print.Id == key)).Fold(workspace, static (held,
                    entry) => held with { View = held.View with { LeftOut = held.View.LeftOut.SymmetricExcept([entry]) } })
                : workspace.View.Wall is WallState.Every every ? workspace with { View = workspace.View with { Wall = every with { Target = every.Target == id ? None : id } } } : workspace)),
        }),
        Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new Metric.Points(320f)), FillOdd = false, Spacing = Some<Metric>(new Metric.Points(20f)) },
        Face = WallRow,
        Added = None,
        Activated = Some<Func<Workspace, QueuedRender, IO<Unit>>>(static (workspace, entry) => workspace.MorningWall
            ? OpenPrint(workspace, entry) : ViewRows.Stand(workspace, entry) >> FinishingPanel.Page(workspace, PanelInterface.Picture)),
        Renamed = None,
        Ordered = false,
    };

    public static Group<Workspace> Wall { get; } = new() {
        Content = static (snapshot, session, theme, _) => snapshot.Targets.Head.Map(workspace => {
            int count = WallEntries.Member.Read(workspace).Map(static entries => entries.Count).IfNone(0);
            float height = session.Stage.Active.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
            float available = float.Max(theme.Control, height - (workspace.MorningWall ? 88f : 148f));
            return Seq<Row<Workspace>>(
                new Display<Workspace>((held, _) => Some(WallHeader(held))),
                WallEntries with {
                    Arrangement = new Arrangement.Gallery {
                        FillOdd = false,
                        Tile = new Sizing.Fixed(new Metric.Controls(5f)),
                        Spacing = Some<Metric>(new Metric.Points(count > 20 ? 8f : 20f)),
                        Fit = Conversions.Present(count <= 24, (Height: (Metric)new Metric.Points(available),
                            Aspect: Factor.Clamped(1080f / 735f), Caption: (Metric)new Metric.Points(30f))),
                    },
                });
        }).IfNone([]),
    };

    private static View WallHeader(Workspace workspace) {
        string title = Wording.Write(LocalText.Culture, workspace.MorningWall ? "Morning.Title" : "Views.Compare");
        string selected = Wording.Write(LocalText.Culture, "Morning.Selected", ("count", workspace.MorningPrints.Count(entry => !workspace.View.LeftOut.Contains(entry.Id))));
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(title) { Role = TypeRole.Title },
            (workspace.MorningWall ? (View)PanelLayout.Note(selected) : new View.Layers()).Stretched(PhysicalAxis.Horizontal),
            PanelLayout.Button(Wording.Write(LocalText.Culture, "Morning.Close"), Some(Workspace.Write(workspace.Document, view => (workspace with { View = view }).ShutWall().View)))) {
            Align = UnitPoint.Center,
        }.Stretched(PhysicalAxis.Horizontal);
    }

    private static Item<QueuedRender> WallRow(Workspace workspace, QueuedRender entry)
        => workspace.MorningWall ? SessionRow(workspace, entry) : ViewRows.Proof(workspace, entry) with {
            Note = Conversions.Present(workspace.View.Wall is WallState.Every { Target: var target } && target == Some(entry.Id), Wording.Write(LocalText.Culture, "Wall.PickLook"))
                || entry.Look.Map(id => workspace.Looks.FindStack(id).Map(look => Wording.Write(LocalText.Culture, "Wall.Wears",
                        ("look", look.DisplayName(LocalText.Culture))))
                    .IfNone(static () => Wording.Write(LocalText.Culture, "Views.UnavailableLook"))),
        };

    private static bool IsPrint(Workspace workspace, QueuedRender entry)
        => workspace.Run.HasKept(entry.Id);

    private static Option<int> SelectedMoment(Workspace workspace, QueuedRender entry)
        => workspace.View.Entry.Filter(id => id == entry.Id).Map(_ => workspace.View.Moment);

    internal static ItemPicture.Live RunPicture(Workspace workspace, QueuedRender entry, Option<TakeProgress> take, Fin<EffectChain> grade) {
        Option<KeptGeneration> print = SelectedMoment(workspace, entry).Bind(at => workspace.Run.Generation(entry.Id, at)) || workspace.Run.AvailablePrints.Find(entry.Id);
        bool live = workspace.Run.Rendering == Some(entry.Id) && workspace.Picture.Frame.IsSome && workspace.Picture.Active.Exists(render => render.Id == workspace.Picture.SourceId);
        Workspace proof = workspace with { View = workspace.View with { Entry = Some(entry.Id), Moment = print.Map(static kept => kept.Moment.To()).IfNone(0), Preview = None } };
        PictureCache cache = PictureCache.Of(workspace.Document);
        return new((entry, take, print, grade, workspace.Run.Work.Map(static work => work.Id), LiveRevision: live ? workspace.Picture.Revision : 0L), size =>
            live ? RenderPicture.Frame(cache, workspace, grade, None, size)
                : IO.lift(grade).Bind(stack => RenderPicture.Entry(cache, proof, entry, Some(stack), size, allowKept: print.IsSome, print: print)));
    }

    private static IO<Unit> OpenPrint(Workspace workspace, QueuedRender entry)
        => CameraNavigation.Navigate(workspace.Document,
            from kept in SelectedMoment(workspace, entry).Traverse(moment => ViewRows.Printed(workspace, entry.Id, moment).Bind(ViewRows.LocatedPrint)).As()
                    .Bind(selected => selected.Flatten().Match(Some: value => IO.pure(Some(value)), None: () =>
                        ViewRows.LocatedPrint(workspace.Run.AvailablePrints.Find(entry.Id))))
            from stored in IO.lift(kept.ToFin(Fault.Of(FinishingReason.Missing, entry.Label)))
            from grade in IO.lift(workspace.Run.Grade(entry, workspace.Looks, workspace.Stack))
            from stood in stored.Camera.Traverse(held => ViewRows.Land(workspace.Document, held, workspace.Picture.LiveViewport)).As()
            from shown in FinishingPanel.Page(workspace, PanelInterface.Views, view => ViewRows.Located(workspace, view, entry, stored.Kept.Moment.To(), Some((stored.Kept, grade))) with {
                ShowViewport = false,
                Plain = false,
                Preview = None,
            })
            select unit);
}
