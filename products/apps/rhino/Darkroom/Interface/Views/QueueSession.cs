using Darkroom.Interface.Files;
using Darkroom.Interface.Filmstrips;
using Darkroom.Interface.Cameras;
using Darkroom.Interface.Picture;
using Darkroom.Output;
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

namespace Darkroom.Interface.Views;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueSession {

    // --- [NIGHT]

    public static Items<DarkroomState, QueuedRender> NightEntries { get; } = ViewRows.Entries with {
        Member = new Property<DarkroomState, Seq<QueuedRender>>(new Key.Named(nameof(NightEntries)), DarkroomWords.Write(LocalText.Culture, "Night.Title"),
            static room => Some(room.Run.Entries)),
        Selected = new Field<DarkroomState, Option<Key>>(new Property<DarkroomState, Option<Key>>(new Key.Named("Rendering"), DarkroomWords.Write(LocalText.Culture, "Night.Title"),
            static room => Some(room.Run.Rendering.Map(DarkroomInterface.KeyOf)))),
        Weight = Some<Func<DarkroomState, QueuedRender, float>>(static (_, entry) => entry.Frames),
        Face = static (room, entry) => SessionRow(room, entry),
        Activated = Some<Func<DarkroomState, QueuedRender, IO<Unit>>>(ViewRows.Select),
        Added = None,
        Ordered = false,
        Renamed = None,
    };

    internal static View.Flex Bar(DarkroomState room, QueuedRender entry, Sizing width, Fraction share, Option<Guid> chosen) {
        bool selected = chosen == Some(entry.Id);
        bool failed = (room.Run.InProgress || room.MorningWall) && room.Run.Skipped(entry.Id).IsSome;
        ColorValue color = failed ? new ColorValue.Hue(PaletteHue.Failed) : DarkroomInterface.Inked(selected ? Fraction.MaxValue : Fraction.Create(0.55f));
        string name = DarkroomPanes.CameraName(room, Some(entry));
        string time = room.Run.Time(entry).Map(ViewRows.Span).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Views.NoTime"));
        return new(PhysicalAxis.Horizontal, new View.Layers {
            Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Fills = Seq<Material>(new Material.Solid(color)) })]) },
            BoxSizing = new BoxSizing(new Sizing.Share(share), Sizing.Fill),
        }) {
            Key = DarkroomInterface.KeyOf(entry.Id), Align = UnitPoint.Leading,
            BoxSizing = new BoxSizing(width, Sizing.Fill),
            Behavior = Behavior.None with {
                Part = new Part.Press(_ => room.Run.InProgress ? ViewRows.Select(room, entry) : ViewRows.Stand(room, entry)),
                Help = PanelLayout.Note($"{name} · {time}"),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = name, Help = time },
            Style = new(StyleRole.Well) {
                Rules = new([(StyleRole.Well, new ViewStyle {
                Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.12f)))),
                Strokes = selected ? Seq(new Stroke(new ColorValue.Ink(Ink.Strong))) : Seq<Stroke>(),
            })]),
            },
        };
    }

    internal static View Timeline(DarkroomState room, Snapshot<DarkroomState> state,
        RunTimeline timeline, Option<Guid> chosen, Option<string> estimate) {
        Option<Guid> focus = state.Hovered.Bind(ViewRows.EntryId).Filter(id => timeline.Rows.Exists(row => row.Entry.Id == id)) || chosen;
        Seq<View> bars = timeline.Rows.Map<View>(row => Bar(room, row.Entry, new Sizing.Grow(Factor.Clamped(timeline.Weight(row))),
            Fraction.Clamped(row.Share), focus));
        string caption = DarkroomWords.Write(LocalText.Culture, room.Run.InProgress ? "Run.Queue" : "Views.RenderTime");
        Option<string> measure = timeline.Duration.IsSome || timeline.Rows.IsEmpty ? None
            : Some(DarkroomWords.Write(LocalText.Culture, "Files.FrameCount", ("count", timeline.Rows.Sum(static row => (long)row.Work))));
        Option<string> status = estimate || Conversions.Present(timeline.Finish.IsNone && !timeline.Rows.IsEmpty, DarkroomWords.Write(LocalText.Culture, "Night.NoEstimate"));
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

    internal static View SessionPage(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        RunReading run = room.Run;
        bool morning = room.MorningWall;
        bool scheduled = !morning && run.Work.Exists(static work => work.Status is WorkStatus.Ready);
        Instant now = DarkroomPlugIn.Now;
        Seq<QueuedRender> entries = morning ? room.Proofs : run.Entries;
        RunTimeline timeline = run.Timeline(entries, now, morning ? TimelinePhase.Morning : TimelinePhase.Run);
        HashSet<Guid> available = morning ? toHashSet(room.MorningPrints.Map(static entry => entry.Id)) : [];
        HashSet<Guid> selected = available.Except(room.View.LeftOut);
        int saved = entries.Count(entry => morning ? available.Contains(entry.Id)
            : run.TakeOf(entry.Id).Exists(take => take.Frames.Count == entry.Frames && take.SkippedAt.IsNone));
        string title = DarkroomWords.Write(LocalText.Culture, morning ? "Morning.Title" : run.Paused ? "Run.Paused" : scheduled ? "Run.Queued" : "Night.Title");
        string summary = DarkroomWords.Write(LocalText.Culture, morning ? "Morning.Ready" : run.Delivering ? "Run.Publishing" : "Run.Saved",
            ("done", saved), ("total", entries.Count));
        Option<NodaTime.Duration> elapsed = from first in timeline.Started from last in timeline.CompletedAt where last >= first select last - first;
        Option<string> estimate = morning ? elapsed.Map(ViewRows.Span)
            : timeline.Remaining.Map(left => DarkroomWords.Write(LocalText.Culture, "Run.Left", ("span", ViewRows.Span(left))));
        HashMap<Guid, DeliverySize> sizes = room.Delivery.Plan.Map(plan => toHashMap(plan.Files.OfType<PlannedFile.Print>()
            .GroupBy(static file => file.View).Select(static group => (group.Key, DeliverySize.Of(toSeq(group)))))).IfNone([]);
        Seq<DeliverySize> quoted = toSeq(selected).Choose(sizes.Find).Strict();
        Option<string> figure = morning ? Some(selected.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Morning.None")
            : quoted.Count == selected.Count ? FileRows.SizeText(Monoid.combine(quoted))
            : DarkroomWords.Write(LocalText.Culture, "Morning.Selected", ("count", selected.Count)))
            : run.Estimate.Filter(static estimate => estimate.Total > 0).Map(static estimate => (double)estimate.Completed / estimate.Total)
                .Map(share => share.ToString("P0", LocalText.Culture));
        IO<Unit> Toggle(QueuedRender entry) => when(available.Contains(entry.Id), DarkroomState.Write(room.Document,
            view => view with { LeftOut = view.LeftOut.SymmetricExcept([entry.Id]) })).As();
        View list = ViewRows.Listed(form, morning ? WallEntries : NightEntries, entry => SessionRow(room, entry, sizes.Find(entry.Id), timeline.Due.Find(entry.Id)),
            PanelLayout.Thumbnails(70f, 48f), morning ? Option<Guid>.None : room.View.Entry || run.Rendering,
            morning ? Toggle : entry => ViewRows.Select(room, entry), morning ? Some<Func<QueuedRender, IO<Unit>>>(entry => OpenPrint(room, entry)) : None);
        bool clear = !selected.IsEmpty && selected.Count == available.Count;
        View prints = morning ? PanelLayout.Section(DarkroomWords.Write(LocalText.Culture, "Files.Prints"), [list],
            Some<View>(PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, clear ? "Morning.Clear" : "Morning.All"),
                Conversions.Present(!available.IsEmpty, DarkroomState.Write(room.Document, view => view with {
                    LeftOut = clear ? view.LeftOut.Union(available) : view.LeftOut.Except(available),
                }))))) : list;
        View heading = PanelLayout.Heading(title, summary, figure.Map<View>(value => new View.Text(value) { Role = morning ? TypeRole.Title : TypeRole.Figure }).ToSeq());
        Seq<View> controls = morning ? [
            PanelLayout.Button(selected.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Files.Choose")
                : DarkroomWords.Write(LocalText.Culture, "Morning.Deliver", ("count", selected.Count)),
                Conversions.Present(!selected.IsEmpty, DarkroomPanel.Page(room, DarkroomInterface.Files, view => view with { DeliveryRun = run.Work.Map(static work => work.Id) }))),
            PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Morning.Close"), Some(DarkroomPanel.Page(room, DarkroomInterface.Views))),
        ] : [
            .. Conversions.Present(run.CanControlRenderer && !run.Delivering, PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, run.Paused ? "Run.Resume" : "Run.Pause"),
                Some(QueueRun.Act(room.Document, run.Paused ? new RunAct.Continue() : new RunAct.Pause())))).ToSeq(),
            PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Run.Stop"), Some(QueueRun.Act(room.Document, new RunAct.Stop()))),
        ];
        Option<string> hint = morning ? Conversions.Present(selected.IsEmpty, DarkroomWords.Write(LocalText.Culture,
            available.IsEmpty ? "Morning.NoSaved" : "Morning.Choose")) : scheduled ? run.Summary(DarkroomPlugIn.Zone, now)
            : Conversions.Present(!run.Delivering, DarkroomWords.Write(LocalText.Culture,
                !run.CanControlRenderer ? "Run.PauseThere" : run.Paused ? "Run.Held" : run.CanPause ? "Run.PauseHonest" : "Run.PauseRestart"));
        return PanelLayout.Stage(layout, heading, [
            new View.Flex(PhysicalAxis.Vertical, PanelLayout.Rule, Timeline(room, form.State, timeline, run.Rendering, estimate)) {
                BoxSizing = new BoxSizing(layout.Axis == PhysicalAxis.Horizontal ? DarkroomInterface.Fixed(210f) : Sizing.Fill, Sizing.Content),
            },
            prints, .. morning ? Seq<View>() : Seq(QueuePlanning.Schedule(room)),
        ], controls, hint);
    }

    private static Item<QueuedRender> SessionRow(DarkroomState room, QueuedRender entry, Option<DeliverySize> bytes = default,
        Option<(Option<Instant> Start, Option<Instant> Finish)> due = default) {
        RunReading run = room.Run;
        Option<TakeProgress> take = run.TakeOf(entry.Id);
        bool morning = room.MorningWall;
        bool available = morning && IsPrint(room, entry);
        int frames = take.Map(static progress => progress.Frames.Count).IfNone(0);
        bool active = run.Rendering == Some(entry.Id);
        bool retrying = run.Retrying.Exists(ids => ids.Contains(entry.Id));
        bool deferred = run.Running && !active && frames < entry.Frames && run.Skipped(entry.Id).IsNone
            && run.Work.Bind(static work => work.Data.Failure).IfNone(run.Settings.Failure) is TakeFailure.Last
            && take.Exists(static progress => progress.PriorFailure.IsSome);
        Fin<EffectChain> grade = run.Grade(entry, room.Looks, room.Stack);
        Option<string> failure = run.Skipped(entry.Id)
            || Conversions.Present(morning && !available && frames is not 0, DarkroomWords.Write(LocalText.Culture, "Morning.Missing"))
            || (morning && available ? grade.Match<Option<string>>(Succ: static _ => None,
                Fail: static error => Some(error.Message)) : None);
        Option<string> savedAt = take.Bind(static progress => progress.FinishedAt).Map(at => DarkroomWords.Write(LocalText.Culture,
            take.Exists(static held => held.PriorFailure.IsSome) ? "Morning.SecondTry" : "Run.RowSaved", ("clock", ViewRows.Clock(at))));
        string PrintDetails() {
            string size = ViewRows.SizeOf(entry.Size, room.Picture.Prints.Find(entry.Id).Map(static kept => kept.Camera));
            return savedAt.Map(time => DarkroomWords.Write(LocalText.Culture, "Morning.PrintDetails", ("size", size), ("clock", time))).IfNone(size);
        }

        string retry = morning ? DarkroomWords.Write(LocalText.Culture, "Morning.Retry") : DarkroomWords.Write(LocalText.Culture, "Run.RetryLast");
        return new Item<QueuedRender>(entry.Label) {
            Picture = RunPicture(room, entry, take, grade),
            Omitted = morning && (!available || room.View.LeftOut.Contains(entry.Id)),
            On = Conversions.Present(morning && available, Row.Of(static (QueuedRender held) => held.Active) with {
                Control = ControlForm.Check,
                Name = entry.Label,
            }),
            Reading = available ? bytes.Filter(static amount => amount.Count > 0).Map(FileRows.SizeText)
                : failure.Map(static _ => DarkroomWords.Write(LocalText.Culture, "Views.LeftOut"))
                    || (!morning ? savedAt || due.Bind(static time => time.Finish)
                        .Map(at => DarkroomWords.Write(LocalText.Culture, "Run.RowAbout", ("clock", ViewRows.Clock(at)))) : None),
            Note = Conversions.Present(retrying || deferred, DarkroomWords.Write(LocalText.Culture, "Run.RetryQueued"))
                || failure.Map(reason => take.Bind(static held => held.SkippedAt)
                        .Map(at => DarkroomWords.Write(LocalText.Culture, "Run.Reason", ("reason", reason), ("clock", ViewRows.Clock(at)))).IfNone(reason))
                || Conversions.Present(available && frames < entry.Frames, DarkroomWords.Write(LocalText.Culture, "Run.Saved", ("done", frames), ("total", entry.Frames)))
                || (morning ? Some(available ? PrintDetails() : DarkroomWords.Write(LocalText.Culture, "Morning.Unfinished"))
                          : (active, entry.Frames) switch {
                              (true, > 1) => Some(DarkroomWords.Write(LocalText.Culture, "Run.RowFrame",
                                  ("current", run.Position.Map(static frame => (long)frame.To() + 1).IfNone(frames + 1L)), ("total", entry.Frames))),
                              (true, _) => run.CurrentRender.Map(held => DarkroomWords.Write(LocalText.Culture, "Run.Elapsed", ("span", ViewRows.Span(held.Elapsed)))),
                              _ => due.Bind(static time => time.Start).Map(at => DarkroomWords.Write(LocalText.Culture, "Run.RowStarts", ("clock", ViewRows.Clock(at))))
                                  || run.Time(entry).Filter(_ => frames == entry.Frames).Map(ViewRows.Span),
                          }),
            Progress = failure.Map<Progress>(static reason => new Progress.Failed(Error.New(reason))) || run.Of(entry.Id),
            Actions = [
                .. Conversions.Present(morning && available, (Command<QueuedRender>)Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Morning.Open"),
                    held => OpenPrint(room, held))).ToSeq(),
                .. Conversions.Present(!retrying && run.CanRetry(entry.Id), (Command<QueuedRender>)Row.Run<QueuedRender>(retry,
                    held => QueueRun.Act(room.Document, new RunAct.Retry(held.Id))) with { Emphasis = Emphasis.Primary }).ToSeq(),
            ],
        };
    }

    internal static IO<Unit> Review(RhinoDoc doc)
        => from panel in DarkroomPanel.Interface.Show(doc, expand: true)
           from opened in panel.Session.Show(state => state with { Layout = state.Layout with { Tool = DarkroomInterface.Views } })
           from wall in DarkroomState.Write(doc, static view => view with { Wall = new WallState.Morning(view.Wall.Seen) })
           select unit;

    // --- [WALL]

    public static Items<DarkroomState, QueuedRender> WallEntries { get; } = ViewRows.Entries with {
        Member = new Property<DarkroomState, Seq<QueuedRender>>(new Key.Named("Prints"), DarkroomWords.Write(LocalText.Culture, "Morning.Title"), static room => Some(
            room.MorningWall ? room.Proofs.Map(entry => IsPrint(room, entry) ? entry with { Active = !room.View.LeftOut.Contains(entry.Id) } : entry) : room.Queue.Entries)) {
            Write = Some<Func<DarkroomState, Seq<QueuedRender>, Fin<DarkroomState>>>(static (room, prints) => room.MorningWall
                ? room with { View = room.View.Kept(toHashSet(room.MorningPrints.Map(static entry => entry.Id)), prints) } : room),
        },
        Selected = new Field<DarkroomState, Option<Key>>(new Property<DarkroomState, Option<Key>>(new Key.Named("PrintTarget"),
            DarkroomWords.Write(LocalText.Culture, "Morning.Title"),
            static room => Some(room.View.Wall is WallState.Every { Target: var target } ? target.Map(DarkroomInterface.KeyOf) : None)) {
            Write = Some<Func<DarkroomState, Option<Key>, Fin<DarkroomState>>>(static (room, key) => key.Traverse(DarkroomInterface.IdOf).As().Map(id => room.MorningWall
                ? id.Filter(key => room.MorningPrints.Exists(print => print.Id == key)).Fold(room, static (held,
                    entry) => held with { View = held.View with { LeftOut = held.View.LeftOut.SymmetricExcept([entry]) } })
                : room.View.Wall is WallState.Every every ? room with { View = room.View with { Wall = every with { Target = every.Target == id ? None : id } } } : room)),
        }),
        Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new Metric.Points(320f)), FillOdd = false, Spacing = Some<Metric>(new Metric.Points(20f)) },
        Face = WallRow,
        Added = None,
        Activated = Some<Func<DarkroomState, QueuedRender, IO<Unit>>>(static (room, entry) => room.MorningWall
            ? OpenPrint(room, entry) : ViewRows.Stand(room, entry) >> DarkroomPanel.Page(room, DarkroomInterface.Picture)),
        Renamed = None,
        Ordered = false,
    };

    public static Group<DarkroomState> Wall { get; } = new() {
        Content = static (snapshot, session, theme, _) => snapshot.Targets.Head.Map(room => {
            int count = WallEntries.Member.Read(room).Map(static entries => entries.Count).IfNone(0);
            float height = session.Stage.Active.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
            float available = float.Max(theme.Control, height - (room.MorningWall ? 88f : 148f));
            return Seq<Row<DarkroomState>>(
                new Display<DarkroomState>((held, _) => Some<View>(WallHeader(held))),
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

    private static View WallHeader(DarkroomState room) {
        string title = DarkroomWords.Write(LocalText.Culture, room.MorningWall ? "Morning.Title" : "Views.Compare");
        string selected = DarkroomWords.Write(LocalText.Culture, "Morning.Selected", ("count", room.MorningPrints.Count(entry => !room.View.LeftOut.Contains(entry.Id))));
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(title) { Role = TypeRole.Title },
            (room.MorningWall ? (View)PanelLayout.Note(selected) : new View.Layers()).Stretched(PhysicalAxis.Horizontal),
            PanelLayout.Button(DarkroomWords.Write(LocalText.Culture, "Morning.Close"), Some(DarkroomState.Write(room.Document, view => (room with { View = view }).ShutWall().View)))) {
            Align = UnitPoint.Center,
        }.Stretched(PhysicalAxis.Horizontal);
    }

    private static Item<QueuedRender> WallRow(DarkroomState room, QueuedRender entry)
        => room.MorningWall ? SessionRow(room, entry) : ViewRows.Proof(room, entry) with {
            Note = Conversions.Present(room.View.Wall is WallState.Every { Target: var target } && target == Some(entry.Id), DarkroomWords.Write(LocalText.Culture, "Wall.PickLook"))
                || entry.Look.Map(id => room.Looks.FindStack(id).Map(look => DarkroomWords.Write(LocalText.Culture, "Wall.Wears",
                        ("look", look.DisplayName(LocalText.Culture))))
                    .IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Views.UnavailableLook"))),
        };

    private static bool IsPrint(DarkroomState room, QueuedRender entry)
        => room.Run.HasKept(entry.Id);

    private static Option<int> SelectedMoment(DarkroomState room, QueuedRender entry)
        => room.View.Entry.Filter(id => id == entry.Id).Map(_ => room.View.Moment);

    internal static ItemPicture.Live RunPicture(DarkroomState room, QueuedRender entry, Option<TakeProgress> take, Fin<EffectChain> grade) {
        Option<KeptGeneration> print = SelectedMoment(room, entry).Bind(at => room.Run.Generation(entry.Id, at)) || room.Run.AvailablePrints.Find(entry.Id);
        bool live = room.Run.Rendering == Some(entry.Id) && room.Picture.Frame.IsSome && room.Picture.Active.Exists(render => render.Id == room.Picture.SourceId);
        DarkroomState proof = room with { View = room.View with { Entry = Some(entry.Id), Moment = print.Map(static kept => kept.Moment.To()).IfNone(0), Preview = None } };
        PictureCache cache = PictureCache.Of(room.Document);
        return new((entry, take, print, grade, room.Run.Work.Map(static work => work.Id), LiveRevision: live ? room.Picture.Revision : 0L), size =>
            live ? RenderPicture.Frame(cache, room, grade, None, size)
                : IO.lift(grade).Bind(stack => RenderPicture.Entry(cache, proof, entry, Some(stack), size, allowKept: print.IsSome, print: print)));
    }

    private static IO<Unit> OpenPrint(DarkroomState room, QueuedRender entry)
        => CameraNavigation.Navigate(room.Document,
            from kept in SelectedMoment(room, entry).Traverse(moment => ViewRows.Printed(room, entry.Id, moment).Bind(ViewRows.LocatedPrint)).As()
                    .Bind(selected => selected.Flatten().Match(Some: value => IO.pure(Some(value)), None: () =>
                        ViewRows.LocatedPrint(room.Run.AvailablePrints.Find(entry.Id))))
            from stored in IO.lift(kept.ToFin(Fault.Of(DarkroomReason.Missing, entry.Label)))
            from grade in IO.lift(room.Run.Grade(entry, room.Looks, room.Stack))
            from stood in stored.Camera.Traverse(held => ViewRows.Land(room.Document, held, room.Picture.LiveViewport)).As()
            from shown in DarkroomPanel.Page(room, DarkroomInterface.Views, view => ViewRows.Located(room, view, entry, stored.Kept.Moment.To(), Some((stored.Kept, grade))) with {
                ShowViewport = false,
                Plain = false,
                Preview = None,
            })
            select unit);

}
