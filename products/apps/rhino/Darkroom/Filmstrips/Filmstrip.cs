using System.Globalization;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Pictures;
using Darkroom.Queue;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Darkroom.Styles;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Filmstrips;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record StripLayout(float Width, float Scale, float Height, float Rest, float Chosen, float Lean, float Side, float Bottom) {
    public const float Inset = 6f;
    public const float End = 34f;
    public const float EndGap = 2f;

    public float Available => float.Max(1f, Width - 2f * (Side + Inset));

    public SKSize Levels(SolvedTheme theme, ScopeKind scope)
        => new(float.Clamp(Available - 4f * (theme.Control + theme.Points(Gap.Row)), 1f, 560f),
            scope == ScopeKind.Histogram ? Height + theme.Control / 2f : Height + 2.5f * theme.Control);

    public static Option<StripLayout> Of(SessionView session)
        => session.Stage.Active.Map(static region => region.Frame.Size).IfNone(session.Stage.Bounds.Size) switch {
            not { Width: > 0f and < float.PositiveInfinity, Height: >= 330f and < float.PositiveInfinity } => None,
            ({ Width: < 600f } or { Height: < 420f }) and var picture => Some(new StripLayout(picture.Width, session.Stage.Scale, 46f, 40f, 112f, 20f, 10f, 8f)),
            var picture => Some(new StripLayout(picture.Width, session.Stage.Scale, 64f, 58f, 168f, 36f, 70f, 14f)),
        };

    public Metric Margin(SolvedTheme theme) => new Metric.Points(float.Max(0f, Bottom - theme.Points(Gap.Float)));

    public Option<SKSizeI> Rendered(Workspace workspace)
        => workspace.Picture.Frame.Map(static graded => graded.Extent).Map(pixels => {
            double scale = double.Min(1d, Scale * double.Max((double)Chosen / pixels.Width, (double)Height / pixels.Height));
            return new SKSizeI(int.CreateSaturating(double.Ceiling(pixels.Width * scale)), int.CreateSaturating(double.Ceiling(pixels.Height * scale)));
        });

    public CollectionView<T> Framed<T>(CollectionView<T> collection, float controls) where T : notnull {
        Seq<T> items = collection.Items.Value.IfNone([]);
        const float Spacing = 3f;
        bool selected = collection.Chosen.Bind(static choice => choice.Value).Bind(static selection => selection.Lead)
            .Exists(key => items.Exists(item => collection.Identity(item) == key));
        bool gallery = collection.Weight.IsNone && controls > 0f;
        float budget = float.Max(1f, Available - controls);
        float lead = selected ? Chosen : Rest;
        int fits = 1 + int.Max(0, int.CreateSaturating(float.Floor((budget - lead) / (Rest + Spacing))));
        int count = int.Min(items.Count, int.Min(fits, ComparisonPage.Length));
        float ideal = items.IsEmpty ? 0f : lead + (count - 1) * (Rest + Spacing);
        float hover = gallery ? float.Clamp(budget - ideal, 0f, Lean) : Lean;
        float workspace = gallery ? float.Min(budget, ideal + hover) : budget;
        return collection with {
            Arrangement = new Arrangement.Frames {
                Height = PanelInterface.Fixed(Height),
                Rest = PanelInterface.Fixed(Rest) with { Limits = new Limits(new Metric.Points(gallery ? Rest : 1f), None) },
                Chosen = new Metric.Points(float.Clamp(workspace - hover - (count > 1 ? Rest + Spacing : 0f), Rest, Chosen)),
                Widths = gallery ? FramePolicy.Preserved : FramePolicy.Adaptive,
                Hovered = new Metric.Points(!gallery && selected ? 0f : hover),
                Magnified = new Metric.Points(63f),
                Neighbours = [new Metric.Points(35f), new Metric.Points(20f)],
                Spacing = new Metric.Points(Spacing),
                DenseGap = new Metric.Points(1f),
                CaptionMin = new Metric.Points(Rest),
                CaptionAlignment = UnitPoint.BottomLeading,
            },
            BoxSizing = new BoxSizing(PanelInterface.Fixed(float.Max(1f, workspace)), Sizing.Content),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filmstrip {
    private static readonly StyleRole s_margin = new();
    private static readonly StyleRole s_surface = new();
    private static readonly StyleRole s_end = new();
    private static readonly StyleRole s_selection = new();
    private static readonly ImageFit s_height = new(static (frame, image) => {
        float width = frame.Height * image.Width / float.Max(1f, image.Height);
        return new SKRect(frame.MidX - width / 2f, frame.Top, frame.MidX + width / 2f, frame.Bottom);
    });
    private static readonly ViewStyle s_lit = ViewStyle.Unpainted with {
        Opacity = Fraction.MaxValue,
        Text = new ColorValue.Ink(Ink.Strong),
        Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Ink(Ink.Strong) { Alpha = Fraction.Create(0.14f) })),
    };
    private static readonly StyleSheet s_film = new([
            (s_surface, ViewStyle.Unpainted with {
                Lengths = [
                    (LengthProperty.Radius, new Metric.Points(4f)), (LengthProperty.Inset, new Metric.Points(StripLayout.Inset)),
                    (LengthProperty.Gap, new Metric.Points(StripLayout.Inset)),
                ],
                Transition = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(420), Easing.Validated(0.32d, 0.72d, 0.2d, 1d).ThrowIfFail()),
            }),
            (s_end, new ViewStyle { Lengths = [(LengthProperty.Gap, new Metric.Points(StripLayout.EndGap))] }),
            (StyleRole.Button, ViewStyle.Unpainted with {
                Lengths = [(LengthProperty.Inset, new Metric.Points(0f)), (LengthProperty.Extent, new Metric.Points(16f))],
                Text = Overlays.StripInk,
                Transition = PanelInterface.Move,
                States = [(StyleState.Chosen, s_lit), (StyleState.Primary, s_lit), (StyleState.Hovered, s_lit)],
            }),
            (StyleRole.Card, ViewStyle.Unpainted with {
                Transition = PanelInterface.Move,
                Clip = Clipping.Content,
                Lengths = [(LengthProperty.Radius, new Metric.Points(2f))],
                States = [
                    (StyleState.Muted, new ViewStyle { Opacity = Fraction.Create(0.28f) }),
                    (StyleState.Refused, new ViewStyle {
                        Strokes = Seq(new Stroke(new ColorValue.Fixed(new Unicolour("#FF6242")))),
                        Lengths = [(LengthProperty.Stroke, new Metric.Points(1.5f))],
                    }),
                ],
            }),
            (s_selection, ViewStyle.Unpainted with {
                Strokes = Seq(new Stroke(Overlays.White with { Alpha = Fraction.Create(0.88f) })),
                Lengths = [(LengthProperty.Stroke, new Metric.Points(1f)), (LengthProperty.Radius, new Metric.Points(2f))],
            }),
            (StyleRole.OverlayCaption, ViewStyle.Unpainted with {
                Text = Overlays.White,
                Lengths = [(LengthProperty.Inset, new Metric.Points(5f))],
                Fills = Seq<Paint>(new Paint.Gradient(new ColorRamp.Smooth([
                    new Stop(Overlays.Black with { Alpha = Fraction.MinValue }, Fraction.Create(0.4f)),
                    new Stop(Overlays.Black with { Alpha = Fraction.Create(0.62f) }, Fraction.MaxValue),
                ]), new GradientShape.Linear(90f))),
            }),
    ]);

    public static Pane<Workspace> Pane { get; } = new("Strip", new Place.Floating(UnitPoint.Bottom) { Region = Region.Active },
        new Group<Workspace> {
            Content = static (snapshot, session, theme, _) => snapshot.Targets.Head.Bind(workspace => workspace.Strip(session).Bind(content => StripLayout.Of(session)
                .Map(layout => Seq<Row<Workspace>>(Row.Show<Workspace>(Label(content), _ => Film(workspace, content, layout, snapshot, session, theme)))))).IfNone([]),
        }) {
        Style = new(StyleRole.Flex),
        Tier = Tier.Strip,
        Shown = static (workspace, session) => workspace.Strip(session).IsSome,
    };

    // --- [PRESENTATION]

    private static View.Layers Film(Workspace workspace, StripContent content, StripLayout layout, Snapshot<Workspace> snapshot, SessionView session, SolvedTheme theme)
        => new(content switch {
            StripContent.Levels => new View.Flex(PhysicalAxis.Horizontal, ToneScope.Rows(workspace, layout.Levels(theme, workspace.View.Scope)).Map(row => Form.Button(row, snapshot))) {
                Style = new(s_surface) { Rules = s_film }, Align = UnitPoint.Center, Gap = Gap.Row,
            },
            StripContent.Night => Surfaced(layout, snapshot, Views(workspace, QueueSession.NightEntries, snapshot, layout.Available / layout.Height), [], []),
            StripContent.Views when session.Tool == PanelInterface.Views => Surfaced(layout, snapshot, Views(workspace, ViewRows.Entries, snapshot), [Every], [Add]),
            StripContent.Views => Surfaced(layout, snapshot, Views(workspace, ViewRows.Entries, snapshot), Modes(workspace.PictureStrip, views: true), [Every, Add]),
            StripContent.Strengths { Source: var source } when new TestStrip(source).Bands(workspace).Strict() is { IsEmpty: false } bands
                => Surfaced(layout, snapshot, Strengths(workspace, layout, source, bands, snapshot.Hovered), Modes(content), [Lay(source), Every]),
            StripContent.Looks or StripContent.Strengths => Surfaced(layout, snapshot, Looks(workspace, layout, snapshot.Hovered),
                Modes(new StripContent.Looks()), [Lay(new StripSource.Looks()), Styles], captions: true),
        }) {
            Style = new(s_margin) { Rules = new([(s_margin, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Inset, layout.Margin(theme))] })]) },
        };

    private static View Surfaced<T>(StripLayout layout, Snapshot<Workspace> snapshot, CollectionView<T> collection,
        Seq<Command<Workspace>> left, Seq<Command<Workspace>> right, bool captions = false) where T : notnull {
        const float Edge = StripLayout.End - StripLayout.Inset;
        return left.IsEmpty && right.IsEmpty ? Shelf(layout.Framed(collection, 0f)) : new View.Adaptive(context => {
            View start = End(left, labels: false);
            View compact = End(right, labels: false);
            View wide = captions ? End(right, labels: true) : compact;
            SKSize probe = new(float.PositiveInfinity, layout.Height);
            float natural = Reserved(wide);
            bool labelsFit = captions && layout.Available - natural >= layout.Chosen + layout.Rest;
            View end = labelsFit ? wide : compact;
            float reserved = labelsFit || !captions ? natural : Reserved(compact);
            return Shelf(Fixed(start), layout.Framed(collection, reserved), Fixed(end));

            float Reserved(View tail) => InnerWidth(Shelf(start, new View.Layers(), tail));
            float InnerWidth(View view) => float.Max(0f, context.Measure(view, probe).Width - 2f * StripLayout.Inset);
            View Fixed(View end) => end with { BoxSizing = end.BoxSizing with { Width = PanelInterface.Fixed(InnerWidth(Shelf(end))) } };
        });

        View.Flex Shelf(params Seq<View> contents) => new(PhysicalAxis.Horizontal, contents) {
            Style = new(s_surface) { Rules = s_film },
        };

        View.Flex End(Seq<Command<Workspace>> actions, bool labels)
            => new(PhysicalAxis.Vertical, actions.Map(action => {
                bool label = labels || action.Icon.IsNone;
                View button = Form.Button(action with { Help = action.Help || action.Name, Name = label ? action.Name : None, Icon = action.Icon }, snapshot);
                return button with {
                    Key = action.Key,
                    Spoken = button.Spoken with { Label = action.Name },
                    BoxSizing = new BoxSizing(label ? Sizing.Fill : PanelInterface.Fixed(Edge), PanelInterface.Fixed((layout.Height - StripLayout.EndGap) / 2f)),
                };
            })) { Style = new(s_end), BoxSizing = new BoxSizing(Sizing.Content, PanelInterface.Fixed(layout.Height)) };
    }

    // --- [COMMANDS]

    private static Seq<Command<Workspace>> Modes(StripContent picture, bool views = false)
        => Seq<(StripContent Mode, string Icon)>((picture, picture is StripContent.Strengths ? "Steps" : "Looks"), (new StripContent.Views(), "Views"))
            .Map<Command<Workspace>>(row => Row.Change<Workspace>(Label(row.Mode), held => held with {
                View = (held.Walled ? held.ShutWall().View : held.View) with {
                    ViewsStrip = row.Mode is StripContent.Views && !views,
                    Preview = None,
                },
            }) with {
                Icon = Overlays.IconFor(row.Icon),
                Emphasis = (row.Mode is StripContent.Views) == views ? Emphasis.Primary : Emphasis.Standard,
            });

    private static string Label(StripContent content)
        => Wording.Write(LocalText.Culture, content switch {
            StripContent.Looks => "Strip.Looks",
            StripContent.Strengths => "Strip.Steps",
            StripContent.Views => "Strip.Views",
            StripContent.Levels => "Strip.Levels",
            StripContent.Night => "Strip.Night",
        });

    private static Command<Workspace> Lay(StripSource source)
        => Row.Run<Workspace>(Wording.Write(LocalText.Culture, source is StripSource.Strengths ? "Strip.Steps" : "Strip.RenderLooks"),
            workspace => Workspace.Write(workspace.Document, view => {
                Workspace live = workspace with { View = view };
                TestStrip strip = new(source);
                return (live.Walled ? live.ShutWall() : live).Tooled(Some<PictureTool>(new PictureTool.Strip(
                    source is StripSource.Looks ? strip.AtLook(live, SelectedLook(live)) : strip))).View;
            })) with {
            Icon = Overlays.IconFor("Strip"),
            Help = Wording.Write(LocalText.Culture, source is StripSource.Strengths ? "Strip.CompareSteps" : "Strip.Compare"),
        };

    private static Command<Workspace> Styles
        => Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Strip.Styles"), static workspace => ViewportComparison.Open(workspace)) with {
            Icon = Overlays.IconFor("Picture"),
            Help = Wording.Write(LocalText.Culture, "Views.CompareStyles"),
        };

    private static Command<Workspace> Every { get; } = Row.Change(Wording.Write(LocalText.Culture, "Strip.Every"), static (Workspace workspace) =>
        workspace.Walled ? workspace.ShutWall() : workspace with { View = workspace.View with { Preview = None, Wall = new WallState.Every(workspace.View.Wall.Seen) } }) with {
        Icon = Overlays.IconFor("Wall"),
    };

    private static Command<Workspace> Add { get; } = ViewRows.AddView with { Icon = Overlays.IconFor("Add") };

    // --- [COLLECTIONS]

    private static CollectionView<Option<Looks.Look.Stack>> Looks(Workspace workspace, StripLayout layout, Option<Key> hover) {
        CultureInfo culture = LocalText.Culture;
        Option<Guid> active = SelectedLook(workspace);
        Key original = new Key.Named(nameof(PictureReading.Frame));
        Seq<Option<Looks.Look.Stack>> saved = workspace.Looks.Stacks.Map(static look => Some(look));
        Seq<Option<Looks.Look.Stack>> cards = active.IsSome ? saved : [None, .. saved];
        Key Identity(Option<Looks.Look.Stack> item) => item.Map(static look => PanelInterface.KeyOf(look.Id)).IfNone(original);
        return Frames(
            new Key.Named(nameof(StripContent.Looks)), cards, Identity, active.Map(PanelInterface.KeyOf) || Some(original), hover,
            Face,
            item => item.Map(look => ChooseLook(workspace, look)).IfNone(() => Workspace.Write(workspace.Document,
                static view => view with { ModelReference = None, Preview = None })),
            item => Preview(workspace, item.Flatten().Filter(held => workspace.ShowingModel || active != Some(held.Id))
                .Bind(look => workspace.Picture.Frame.Bind(frame => LookLibrary.ForFrame(look, workspace.Stack, frame).ToOption()))
                .Map<PicturePreview>(static stack => new PicturePreview.Chain(stack)) ||
                Conversions.Present<PicturePreview>(workspace.ShowingModel && item.Exists(static look => look.IsNone), new PicturePreview.Chain(workspace.Stack))),
            Some<Func<Option<Looks.Look.Stack>, Edit<string>, IO<Unit>>>((item, edit) => item.Filter(look => look.Place.Writable && edit.Phase == EditPhase.Commit)
                .Map(look => IO.lift(edit.From(Some(look.Name))).Bind(name => EffectGallery.Updated(workspace, new LookEdit.Renamed(look.Id, name), culture))).IfNone(unitIO)));

        Item<Option<Looks.Look.Stack>> Face(Option<Looks.Look.Stack> item) => new(item.Map(look => look.DisplayName(culture))
            .IfNone(() => Wording.Write(culture, workspace.Stack == EffectChain.Empty ? "Light.AsRendered" : "Strip.Edits"))) {
            Picture = workspace.Picture.Frame.Map<ItemPicture>(frame => Frame(RenderPicture.Thumbnail(workspace,
                item.Map(look => LookLibrary.ForFrame(look, workspace.Stack, frame)).IfNone(workspace.Stack), pixels: layout.Rendered(workspace)),
                active == item.Map(static look => look.Id))),
            Note = item.Bind(look => look.Description(culture)),
            Actions = item.Map(Actions).IfNone([]),
        };

        Seq<Command<Option<Looks.Look.Stack>>> Actions(Looks.Look.Stack held) => [
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Strip.Apply"), _ => ChooseLook(workspace, held)),
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Strip.CompareSteps"), _ => Workspace.Write(workspace.Document,
                        view => (workspace with { View = view }).ShutWall().Tooled(Some<PictureTool>(
                            new PictureTool.Strip(new TestStrip(new StripSource.LookSettings(held.Id))))).View)),
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Strip.Compare"), _ => Workspace.Write(workspace.Document, view =>
                        (workspace with { View = view }).ShutWall().Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Looks()).AtLook(workspace, Some(held.Id))))).View)),
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Strip.All"), _ => EffectGallery.ApplyLook(workspace, held, culture) >> Workspace.Write(workspace.Document, view =>
                        view with { Preview = None, Wall = new WallState.Every(view.Wall.Seen) })),
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Strip.Copy"), _ =>
                        from page in FinishingPanel.Page(workspace, PanelInterface.Picture)
                        from applied in EffectGallery.ApplyLook(workspace, held, culture)
                        from snapshot in DocumentGrade.Read(workspace.Document)
                        from drafted in Workspace.Write(workspace.Document, view => view with {
                            Preview = None, Naming = Some(LookDraft.Of(Wording.Write(culture, "Look.Copy", ("look", held.DisplayName(culture))),
                                LookPlace.Document, snapshot.Stack)),
                        })
                        select unit),
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Look.Export"), _ => GradeCommands.Export(workspace.Document, held)),
                    .. Writable(held),
        ];

        Seq<Command<Option<Looks.Look.Stack>>> Writable(Looks.Look.Stack held)
            => held.Place.Writable ? [
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Look.Rename"), _ => FinishingPanel.Interface.Ask(workspace.Document,
                            new Question<string>(Wording.Write(culture, "Look.Rename"), held.Name) { Accept = Wording.Write(culture, "Look.Rename") },
                            name => EffectGallery.Updated(workspace, new LookEdit.Renamed(held.Id, name), culture))),
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Look.MoveTo"), _ => FinishingPanel.Interface.Ask(workspace.Document,
                        new Question<LookPlace>(Wording.Write(culture, "Look.MoveTo"), held.Place,
                        new Group<LookPlace>(Row.Choose<LookPlace, LookPlace>(Wording.Write(culture,
                            "Command.Place"), _ => workspace.Looks.SavePlaces, static (_, place) => place) with {
                            Face = static (_, place) => new Item<LookPlace>(Wording.Place(place, LocalText.Culture)),
                        })), place => EffectGallery.Updated(workspace, new LookEdit.Moved(held.Id, place), culture))),
                    Row.Run<Option<Looks.Look.Stack>>(Wording.Write(culture, "Look.Delete"), _ => EffectGallery.Updated(workspace, new LookEdit.Deleted(held.Id), culture)) with { Emphasis = Emphasis.Destructive },
        ] : [];
    }

    private static IO<Unit> ChooseLook(Workspace workspace, Looks.Look.Stack look) {
        CultureInfo culture = LocalText.Culture;
        Option<Guid> shared = workspace.BaseLook.Map(static held => held.Id);
        IO<Unit> chosen = workspace.View.Wall is WallState.Every { Target.IsSome: true } wall
            ? RenderQueue.Of(workspace.Document).Write(new Commit<RenderQueue>(
                Wording.Write(culture, "Undo.View.Look",
                    ("view", workspace.Queue.Entries.Find(entry => wall.Target == Some(entry.Id)).Map(static entry => entry.Label).IfNone(workspace.Now.Label)),
                    ("look", look.DisplayName(culture))),
                queue => queue.Entries.Find(entry => wall.Target == Some(entry.Id))
                    .ToFin(Fault.Of(FinishingReason.Missing, wall.Target))
                    .Map(entry => queue.Replaced(entry with { Look = Conversions.Present(shared != Some(look.Id), look.Id) }))))
            : when(shared != Some(look.Id) || workspace.LookChanged, EffectGallery.ApplyLook(workspace, look, culture)).As();
        return (chosen >> Workspace.Write(workspace.Document, static view => view with { ModelReference = None })).Ensuring(Preview(workspace, None));
    }

    private static Option<Guid> SelectedLook(Workspace workspace)
        => (workspace.View.Wall is WallState.Every { Target.IsSome: true } wall
            ? wall.Target.Bind(id => workspace.Queue.Entries.Find(entry => entry.Id == id)).Bind(static entry => entry.Look)
            : None) || workspace.BaseLook.Filter(_ => !workspace.LookChanged).Map(static look => look.Id);

    private static CollectionView<QueuedRender> Views(Workspace workspace, Items<Workspace, QueuedRender> views,
        Snapshot<Workspace> snapshot, float aspect = 0f) {
        Seq<QueuedRender> entries = views.Member.Read(workspace).IfNone([]).Filter(entry => views.Holds(workspace, entry)).Strict();
        bool weighted = views.Weight.IsSome;
        RunTimeline timeline = workspace.Run.Timeline(entries, DarkroomPlugIn.Now, weighted ? TimelinePhase.Run : TimelinePhase.Plan);
        Option<Guid> active = views.Weight.IsSome ? workspace.View.Entry || workspace.Run.Rendering
            : workspace.View.Entry || entries.Find(entry => entry.Id == workspace.Picture.SourceId).Map(static entry => entry.Id)
            || entries.Find(entry => entry.View is RenderView.Active && !workspace.Run.Kept.ContainsKey(entry.Id)).Map(static entry => entry.Id);
        HashMap<Guid, float> spans = weighted ? timeline.Weights : [];
        float total = Enumerable.Sum(spans.Values);
        Item<QueuedRender> Face(QueuedRender entry) {
            Item<QueuedRender> item = views.Face(workspace, entry);
            Item<QueuedRender> face = item with {
                Name = Overlays.CameraName(workspace, Some(entry)),
                Progress = item.Progress.Filter(static progress => progress is Progress.Failed),
                Omitted = !entry.Active || workspace.Run.Skipped(entry.Id).IsSome || workspace.Run.Missing(entry.Id).IsSome,
            };
            int cells = spans.Find(entry.Id).Filter(_ => total > 0f && entry.Frames > 1)
                .Map(width => int.Min(entry.Frames, int.CreateSaturating(float.Ceiling(aspect * width / total)))).IfNone(1);
            return cells <= 1 ? face : face with {
                Picture = Some<ItemPicture>(new ItemPicture.Drawn(new View.Flex(PhysicalAxis.Horizontal, toSeq(Range(0, cells))
                    .Map(index => workspace.View with { Entry = Some(entry.Id), Moment = int.CreateChecked((long)index * (entry.Frames - 1) / (cells - 1)) })
                    .Map(view => new LivePicture(ViewRows.Picture(workspace with { View = view }, entry)).Grown())) { Gap = Gap.Row })),
            };
        }

        Option<AnimationSeries> finished = workspace.Chosen.Filter(entry => workspace.Run.TakeOf(entry.Id)
            .Map(take => take.Frames.Count >= entry.Frames).IfNone(() => workspace.Run.Kept.ContainsKey(entry.Id)))
            .Bind(static entry => entry.Series).Filter(static series => series.Count > 1);
        bool timed = views.Weight.IsSome || finished.IsSome || entries.Exists(entry => ViewTimeline.Excluded(workspace, entry) || workspace.Run.Time(entry).IsSome);
        Key frames = views.Member.Key;
        CollectionView<QueuedRender> film = Frames(frames, entries, static entry => PanelInterface.KeyOf(entry.Id), active.Map(PanelInterface.KeyOf), snapshot.Hovered,
            Face,
            entry => weighted ? ViewRows.Select(workspace, entry) : ViewRows.Stand(workspace, entry), static _ => unitIO,
            views.Renamed.Map<Func<QueuedRender, Edit<string>, IO<Unit>>>(rename => (entry, edit) => rename(workspace, entry, edit)));
        return film with {
            Weight = Conversions.Present<Func<QueuedRender, float>>(weighted, entry => spans[entry.Id]),
            Track = Conversions.Present<Func<Seq<(QueuedRender Item, float Start, float End)>, View>>(timed, layout =>
                ViewTimeline.Of(workspace, timeline, layout, frames, snapshot, active.Map(PanelInterface.KeyOf), views.Weight.IsSome, finished)),
        };
    }

    private static CollectionView<TestBand> Strengths(Workspace workspace, StripLayout layout, StripSource.Strengths source, Seq<TestBand> bands, Option<Key> hover) {
        Option<Effect> effect = workspace.Stack.Find(source.Effect);
        Option<UnitRect> crop = effect.Bind(held => StrengthCrop(workspace, layout, held));
        Option<string> name = effect.Map(static held => held.Kind.Name);
        return Frames(new Key.Named(nameof(StripContent.Strengths)), bands, static band => band.Id,
            bands.Find(static band => band.Current).Map(static band => band.Id), hover,
            band => new Item<TestBand>(name.Filter(_ => band.Current).Map(effect =>
                Wording.Write(LocalText.Culture, "Strip.Current", ("effect", effect), ("value", band.Label))).IfNone(band.Label)) {
                Actions = [
                    Row.Run<TestBand>(Wording.Write(LocalText.Culture, "Strip.Use", ("value", band.Label)), held => held.Pick(workspace)),
                    Row.Run<TestBand>(Wording.Write(LocalText.Culture, "Strip.CompareSteps"), _ => Workspace.Write(workspace.Document, view =>
                        view with { Preview = None, Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(source))) })),
                ],
                Picture = band.Chain.Map<ItemPicture>(stack => Frame(RenderPicture.Thumbnail(workspace, stack, crop, layout.Rendered(workspace),
                    effect.Map(static held => held.Kind.Scale).IfNone(EffectScale.Broad)), band.Current)),
            },
            band => IO.lift(band.Pick(workspace)).Bind(static run => run).Ensuring(Preview(workspace, None)),
            band => Preview(workspace, band.Filter(static held => !held.Current).Bind(static held => held.Chain).Map<PicturePreview>(static stack => new PicturePreview.Chain(stack))));
    }

    private static ItemPicture.Drawn Frame(ItemPicture.Live picture, bool selected)
        => new(new View.Layers([
            new LivePicture(picture) { Rules = ImageRules.Default with { Fit = s_height } }.Grown(),
            .. selected ? Seq(new View.Layers { Style = new(s_selection) }.Grown()) : [],
        ]));

    private static CollectionView<T> Frames<T>(Key key, Seq<T> items, Func<T, Key> identify, Option<Key> active,
        Option<Key> hover, Func<T, Item<T>> face, Func<T, IO<Unit>> pick, Func<Option<T>, IO<Unit>> preview,
        Option<Func<T, Edit<string>, IO<Unit>>> rename = default) where T : notnull {
        string name = key.Identifier;
        return new CollectionView<T>(
            Bound.ReadOnly(key, name, items), face, identify) {
            Key = key,
            Hover = hover,
            Ordered = false,
            Removable = false,
            Hovered = Some(preview),
            Renamed = rename,
        }.WithSelection(active, pick);
    }

    private static IO<Unit> Preview(Workspace workspace, Option<PicturePreview> preview) => Workspace.Write(workspace.Document, view => view with { Preview = preview });

    internal static Option<UnitRect> StrengthCrop(Workspace workspace, StripLayout layout, Effect effect)
        => from frame in workspace.Picture.Frame
           from size in layout.Rendered(workspace)
           select RenderPicture.StrengthArea(frame.Extent, effect.Kind.Scale, EffectRows.Spot(workspace, effect), size);
}
