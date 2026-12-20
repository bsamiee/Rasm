using Darkroom.Interface.Cameras;
using Darkroom.Interface.Picture;
using Darkroom.Output;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Rhino;
using SuperLinq;

namespace Darkroom.Interface.Views;

internal static class QueueSession {

    // --- [NIGHT]

    public static Items<DarkroomState, QueuedRender> NightEntries { get; } = ViewRows.Entries with {
        Member = new Property<DarkroomState, Seq<QueuedRender>>(new Key.Named(nameof(NightEntries)), DarkroomWords.Write("Night.Title"),
            static room => Some(room.Run.Entries)),
        Selected = new Field<DarkroomState, Option<Key>>(new Property<DarkroomState, Option<Key>>(new Key.Named("Rendering"), DarkroomWords.Write("Night.Title"),
            static room => Some(room.Run.Rendering.Map(DarkroomInterface.KeyOf)))),
        Weight = Some<Func<DarkroomState, QueuedRender, float>>(static (room, entry) =>
            room.Run.Skipped(entry.Id).IsSome ? 0f : (float)room.Run.Time(entry).Map(static span => span.TotalSeconds).IfNone(entry.Frames)),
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
        string time = room.Run.Time(entry).Map(ViewRows.Span).IfNone(static () => DarkroomWords.Write("Views.NoTime"));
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
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans, Option<Guid> chosen, Option<string> estimate, Option<Instant> start, Option<Instant> end) {
        bool timed = spans.ForAll(static span => span.Time.IsSome);
        Option<Guid> focus = state.Hovered.Bind(ViewRows.EntryId).Filter(id => spans.Exists(span => span.Entry.Id == id)) || chosen;
        Seq<View> bars = spans.Map<View>(span => {
            float weight = timed ? span.Time.Map(static time => (float)time.TotalSeconds).IfNone(0f) : span.Entry.Frames;
            return Bar(room, span.Entry, new Sizing.Grow(Factor.Clamped(weight)), Fraction.Clamped(span.Share), focus);
        });
        string caption = DarkroomWords.Write(room.Run.InProgress ? "Run.Queue" : "Views.RenderTime");
        Option<string> ready = end.Map(ViewRows.Clock) || Conversions.Present(estimate.IsNone && !spans.IsEmpty,
            DarkroomWords.Write("Night.NoEstimate"));
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(caption) { Role = TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
                .. estimate.Map<View>(PanelLayout.Note).ToSeq(),
            ]) { Align = UnitPoint.Leading },
            new View.Flex(PhysicalAxis.Horizontal, bars) {
                Style = PanelLayout.Spacing(2f), BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Controls(0.25f))),
            },
            .. start.IsNone && ready.IsNone ? [] : Seq<View>(new View.Flex(PhysicalAxis.Horizontal,
                start.Map<View>(at => PanelLayout.Note(ViewRows.Clock(at))).IfNone(static () => new View.Layers()).Stretched(PhysicalAxis.Horizontal),
                ready.Map<View>(PanelLayout.Note).IfNone(static () => new View.Layers())) {
                Align = UnitPoint.Leading,
            }),
        ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
    }

    internal static View SessionPage(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        RunReading run = room.Run;
        bool morning = room.MorningWall;
        bool scheduled = !morning && run.Work.Exists(static work => work.Status is WorkStatus.Ready);
        Instant now = DarkroomPlugIn.Now;
        Option<Instant> start = run.Work.Bind(static work => work.Checkpoint).Map(static checkpoint => checkpoint.Started)
            || run.Work.Filter(work => scheduled && work.VisibleAt > now).Map(static work => work.VisibleAt);
        Option<(NodaTime.Duration Remaining, Instant Finish)> forecast = run.Estimate.Filter(_ => run.CanControlRenderer && !run.Paused && !run.Delivering)
            .Bind(static estimate => estimate.Prediction);
        Option<Instant> end = morning ? run.Work.Map(static work => work.UpdatedAt) : forecast.Map(static time => time.Finish);
        Seq<QueuedRender> entries = morning ? room.Proofs : run.Entries;
        HashSet<Guid> available = morning ? toHashSet(room.MorningPrints.Map(static entry => entry.Id)) : [];
        HashSet<Guid> selected = available.Except(room.View.LeftOut);
        int saved = entries.Count(entry => morning ? available.Contains(entry.Id)
            : run.TakeOf(entry.Id).Exists(take => take.Frames.Count == entry.Frames && take.SkippedAt.IsNone));
        string title = DarkroomWords.Write(morning ? "Morning.Title" : run.Paused ? "Run.Paused" : scheduled ? "Run.Queued" : "Night.Title");
        string summary = DarkroomWords.Write(morning ? "Morning.Ready" : run.Delivering ? "Run.Publishing" : "Run.Saved",
            ("done", saved), ("total", entries.Count));
        Option<NodaTime.Duration> elapsed = from first in start from last in end where last >= first select last - first;
        Option<string> estimate = morning ? elapsed.Map(ViewRows.Span) : forecast.Map(time => DarkroomWords.Write("Run.Left", ("span", ViewRows.Span(time.Remaining))));
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans = entries.Map(entry =>
            (Entry: entry, Time: run.Time(entry), Share: (float)SavedFrames(run, entry) / int.Max(1, entry.Frames))).Strict();
        Seq<QueuedRender> pending = spans.Filter(span => span.Share < 1f && run.Skipped(span.Entry.Id).IsNone).Map(static span => span.Entry).Strict();
        TakeFailure onFailure = run.Work.Bind(static work => work.Data.Failure).IfNone(run.Settings.Failure);
        Seq<QueuedRender> ordered = toSeq(pending.OrderBy(entry => run.Rendering == Some(entry.Id) ? 0
            : onFailure is TakeFailure.Last && run.TakeOf(entry.Id).Exists(static take => take.PriorFailure.IsSome) ? 2 : 1)).Strict();
        HashMap<Guid, (Option<Instant> Start, Option<Instant> Finish)> due = toHashMap(ordered
            .Scan((Entry: Guid.Empty, Start: Option<Instant>.None, Finish: Conversions.Present(forecast.IsSome, now)),
                (previous, next) => (next.Id, previous.Finish, from at in previous.Finish from remaining in run.Left(next.Id) select at + remaining))
            .Skip(1).Map(static date => (date.Entry, (date.Start, date.Finish))));
        HashMap<Guid, long> sizes = room.Delivery.Plan.Map(plan => toHashMap(plan.Files.OfType<PlannedFile.Print>().GroupBy(static file => file.View)
            .Select(static group => (group.Key, long.CreateSaturating(toSeq(group).Map(static file => (Int128)file.WrittenBytes.IfNone(file.EstimatedBytes)).Sum()))))).IfNone([]);
        Seq<long> quoted = toSeq(selected).Choose(sizes.Find).Filter(static count => count > 0).Strict();
        Option<string> figure = morning ? Some(selected.IsEmpty ? DarkroomWords.Write("Morning.None")
            : quoted.Count == selected.Count ? DarkroomWords.FormatBytes(long.CreateSaturating(quoted.Sum(static amount => (Int128)amount)), LocalText.Culture)
            : DarkroomWords.Write("Morning.Selected", ("count", selected.Count)))
            : run.Estimate.Filter(static estimate => estimate.Total > 0).Map(static estimate => (double)estimate.Completed / estimate.Total)
                .Map(share => share.ToString("P0", LocalText.Culture));
        IO<Unit> Toggle(QueuedRender entry) => when(available.Contains(entry.Id), DarkroomState.Write(room.Document,
            view => view with { LeftOut = view.LeftOut.SymmetricExcept([entry.Id]) })).As();
        View list = ViewRows.Listed(form, morning ? WallEntries : NightEntries, entry => SessionRow(room, entry, sizes.Find(entry.Id), due.Find(entry.Id)),
            PanelLayout.Thumbnails(70f, 48f), morning ? Option<Guid>.None : room.View.Entry || run.Rendering,
            morning ? Toggle : entry => ViewRows.Select(room, entry), morning ? Some<Func<QueuedRender, IO<Unit>>>(entry => OpenPrint(room, entry)) : None);
        bool clear = !selected.IsEmpty && selected.Count == available.Count;
        View prints = morning ? PanelLayout.Section(DarkroomWords.Write("Files.Prints"), [list],
            Some<View>(PanelLayout.Button(DarkroomWords.Write(clear ? "Morning.Clear" : "Morning.All"),
                Conversions.Present(!available.IsEmpty, DarkroomState.Write(room.Document, view => view with {
                    LeftOut = clear ? view.LeftOut.Union(available) : view.LeftOut.Except(available),
                }))))) : list;
        View heading = PanelLayout.Heading(title, summary, figure.Map<View>(value => new View.Text(value) { Role = morning ? TypeRole.Title : TypeRole.Figure }).ToSeq());
        Seq<View> controls = morning ? [
            PanelLayout.Button(selected.IsEmpty ? DarkroomWords.Write("Files.Choose")
                : DarkroomWords.Write("Morning.Deliver", ("count", selected.Count)),
                Conversions.Present(!selected.IsEmpty, DarkroomPanel.Page(room, DarkroomInterface.Files, view => view with { DeliveryRun = run.Work.Map(static work => work.Id) }))),
            PanelLayout.Button(DarkroomWords.Write("Morning.Close"), Some(DarkroomPanel.Page(room, DarkroomInterface.Views))),
        ] : [
            .. Conversions.Present(run.CanControlRenderer && !run.Delivering, PanelLayout.Button(DarkroomWords.Write(run.Paused ? "Run.Resume" : "Run.Pause"),
                Some(QueueRun.Act(room.Document, run.Paused ? new RunAct.Continue() : new RunAct.Pause())))).ToSeq(),
            PanelLayout.Button(DarkroomWords.Write("Run.Stop"), Some(QueueRun.Act(room.Document, new RunAct.Stop()))),
        ];
        Option<string> hint = morning ? Conversions.Present(selected.IsEmpty, DarkroomWords.Write(LocalText.Culture,
            available.IsEmpty ? "Morning.NoSaved" : "Morning.Choose")) : scheduled ? run.Summary(DarkroomPlugIn.Zone)
            : Conversions.Present(!run.Delivering, DarkroomWords.Write(LocalText.Culture,
                !run.CanControlRenderer ? "Run.PauseThere" : run.Paused ? "Run.Held" : run.CanPause ? "Run.PauseHonest" : "Run.PauseRestart"));
        return PanelLayout.Stage(layout, heading, [
            new View.Flex(PhysicalAxis.Vertical, PanelLayout.Rule, Timeline(room, form.State, spans, run.Rendering, estimate, start, end)) {
                BoxSizing = new BoxSizing(layout.Axis == PhysicalAxis.Horizontal ? DarkroomInterface.Fixed(210f) : Sizing.Fill, Sizing.Content),
            },
            prints, .. morning ? Seq<View>() : Seq(QueuePlanning.Schedule(room)),
        ], controls, hint);
    }

    private static Item<QueuedRender> SessionRow(DarkroomState room, QueuedRender entry, Option<long> bytes = default,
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
            || Conversions.Present(morning && !available && frames is not 0, DarkroomWords.Write("Morning.Missing"))
            || (morning && available ? grade.Match<Option<string>>(Succ: static _ => None,
                Fail: static error => Some(error.Message)) : None);
        Option<string> savedAt = take.Bind(static progress => progress.FinishedAt).Map(at => DarkroomWords.Write(LocalText.Culture,
            take.Exists(static held => held.PriorFailure.IsSome) ? "Morning.SecondTry" : "Run.RowSaved", ("clock", ViewRows.Clock(at))));
        string PrintDetails() {
            string size = ViewRows.SizeOf(entry.Size, room.Picture.Prints.Find(entry.Id).Map(static kept => kept.Camera));
            return savedAt.Map(time => DarkroomWords.Write("Morning.PrintDetails", ("size", size), ("clock", time))).IfNone(size);
        }

        string retry = morning ? DarkroomWords.Write("Morning.Retry") : DarkroomWords.Write("Run.RetryLast");
        return new Item<QueuedRender>(entry.Label) {
            Picture = RunPicture(room, entry, take, grade),
            Omitted = morning && (!available || room.View.LeftOut.Contains(entry.Id)),
            On = Conversions.Present(morning && available, Row.Of(static (QueuedRender held) => held.Active) with {
                Control = ControlForm.Check,
                Name = entry.Label,
            }),
            Reading = available ? bytes.Filter(static amount => amount > 0).Map(amount => DarkroomWords.FormatBytes(amount, LocalText.Culture))
                : failure.Map(static _ => DarkroomWords.Write("Views.LeftOut"))
                    || (!morning ? savedAt || due.Bind(static time => time.Finish)
                        .Map(at => DarkroomWords.Write("Run.RowAbout", ("clock", ViewRows.Clock(at)))) : None),
            Note = Conversions.Present(retrying || deferred, DarkroomWords.Write("Run.RetryQueued"))
                || failure.Map(reason => take.Bind(static held => held.SkippedAt)
                        .Map(at => DarkroomWords.Write("Run.Reason", ("reason", reason), ("clock", ViewRows.Clock(at)))).IfNone(reason))
                || Conversions.Present(available && frames < entry.Frames, DarkroomWords.Write("Run.Saved", ("done", frames), ("total", entry.Frames)))
                || (morning ? Some(available ? PrintDetails() : DarkroomWords.Write("Morning.Unfinished"))
                          : (active, entry.Frames) switch {
                              (true, > 1) => Some(DarkroomWords.Write("Run.RowFrame",
                                  ("current", run.Position.Map(static frame => (long)frame.To() + 1).IfNone(frames + 1L)), ("total", entry.Frames))),
                              (true, _) => run.CurrentRender.Map(held => DarkroomWords.Write("Run.Elapsed", ("span", ViewRows.Span(held.Elapsed)))),
                              _ => due.Bind(static time => time.Start).Map(at => DarkroomWords.Write("Run.RowStarts", ("clock", ViewRows.Clock(at))))
                                  || run.Time(entry).Filter(_ => frames == entry.Frames).Map(ViewRows.Span),
                          }),
            Progress = failure.Map<Progress>(static reason => new Progress.Failed(Error.New(reason))) || run.Of(entry.Id),
            Actions = [
                .. Conversions.Present(morning && available, (Command<QueuedRender>)Row.Run<QueuedRender>(DarkroomWords.Write("Morning.Open"),
                    held => OpenPrint(room, held))).ToSeq(),
                .. Conversions.Present(!retrying && run.CanRetry(entry.Id), (Command<QueuedRender>)Row.Run<QueuedRender>(retry,
                    held => QueueRun.Act(room.Document, new RunAct.Retry(held.Id))) with { Emphasis = Emphasis.Primary }).ToSeq(),
            ],
        };
    }

    private static int SavedFrames(RunReading run, QueuedRender entry) => run.TakeOf(entry.Id).Map(static take => take.Frames.Count).IfNone(0);

    internal static IO<Unit> Review(RhinoDoc doc)
        => from panel in DarkroomPanel.Interface.Show(doc, expand: true)
           from opened in panel.Session.Show(state => state with { Layout = state.Layout with { Tool = DarkroomInterface.Views } })
           from wall in DarkroomState.Write(doc, static view => view with { Wall = new WallState.Morning(view.Wall.Seen) })
           select unit;

    // --- [WALL]

    public static Items<DarkroomState, QueuedRender> WallEntries { get; } = ViewRows.Entries with {
        Member = new Property<DarkroomState, Seq<QueuedRender>>(new Key.Named("Prints"), DarkroomWords.Write("Morning.Title"), static room => Some(
            room.MorningWall ? room.Proofs.Map(entry => IsPrint(room, entry) ? entry with { Active = !room.View.LeftOut.Contains(entry.Id) } : entry) : room.Queue.Entries)) {
            Write = Some<Func<DarkroomState, Seq<QueuedRender>, Fin<DarkroomState>>>(static (room, prints) => room.MorningWall
                ? room with { View = room.View.Kept(toHashSet(room.MorningPrints.Map(static entry => entry.Id)), prints) } : room),
        },
        Selected = new Field<DarkroomState, Option<Key>>(new Property<DarkroomState, Option<Key>>(new Key.Named("PrintTarget"),
            DarkroomWords.Write("Morning.Title"),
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
            float height = session.Stage.Regions.Head.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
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
        string title = DarkroomWords.Write(room.MorningWall ? "Morning.Title" : "Views.Compare");
        string selected = DarkroomWords.Write("Morning.Selected", ("count", room.MorningPrints.Count(entry => !room.View.LeftOut.Contains(entry.Id))));
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(title) { Role = TypeRole.Title },
            (room.MorningWall ? (View)PanelLayout.Note(selected) : new View.Layers()).Stretched(PhysicalAxis.Horizontal),
            PanelLayout.Button(DarkroomWords.Write("Morning.Close"), Some(DarkroomState.Write(room.Document, view => (room with { View = view }).ShutWall().View)))) {
            Align = UnitPoint.Center,
        }.Stretched(PhysicalAxis.Horizontal);
    }

    private static Item<QueuedRender> WallRow(DarkroomState room, QueuedRender entry)
        => room.MorningWall ? SessionRow(room, entry) : ViewRows.Proof(room, entry) with {
            Note = Conversions.Present(room.View.Wall is WallState.Every { Target: var target } && target == Some(entry.Id), DarkroomWords.Write("Wall.PickLook"))
                || entry.Look.Map(id => room.Looks.FindStack(id).Map(look => DarkroomWords.Write("Wall.Wears",
                        ("look", look.DisplayName(LocalText.Culture))))
                    .IfNone(static () => DarkroomWords.Write("Views.UnavailableLook"))),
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
            from kept in OpenedPrint(room, entry)
            from stored in IO.lift(kept.ToFin(Fault.Of(DarkroomReason.Missing, entry.Label)))
            from grade in IO.lift(room.Run.Grade(entry, room.Looks, room.Stack))
            from stood in stored.Camera.Traverse(held => ViewRows.Land(room.Document, held, room.Picture.LiveViewport)).As()
            from shown in DarkroomPanel.Page(room, DarkroomInterface.Views, view => ViewRows.Located(room, view, entry, stored.Kept.Moment.To(), Some((stored.Kept, grade))) with {
                ShowViewport = false,
                Plain = false,
                Preview = None,
            })
            select unit);

    private static IO<Option<(KeptGeneration Kept, Option<CameraView> Camera)>> OpenedPrint(DarkroomState room, QueuedRender entry)
        => SelectedMoment(room, entry).Traverse(moment => ViewRows.Printed(room, entry.Id, moment).Bind(ViewRows.LocatedPrint)).As()
            .Bind(selected => selected.Flatten().Match(Some: value => IO.pure(Some(value)), None: () =>
                ViewRows.LocatedPrint(room.Run.AvailablePrints.Find(entry.Id))));
}
