using System.Globalization;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Pictures;
using Darkroom.Queue;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Render;
using Rasm.Skia;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Filmstrips;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record StripContent {
    internal sealed record Bands(StripSource Source) : StripContent;
    internal sealed record Views : StripContent;
    internal sealed record Levels : StripContent;
    internal sealed record Run : StripContent;
}

internal sealed record StripLayout(float Width, float Scale, float Height, float Rest, float Chosen, float Lean, float Side, float Bottom) {
    public const float Inset = 6f;
    public const float End = 34f;
    public const float EndGap = 2f;

    public float Available => float.Max(1f, Width - 2f * (Side + Inset));

    public SKSize Levels(SolvedTheme theme, ScopeKind scope)
        => new(float.Clamp(Available - 4f * (theme.Control + theme.Points(Gap.Row)), 1f, 560f),
            scope.IsHistogram ? Height + theme.Control / 2f : Height + 2.5f * theme.Control);

    public static Option<StripLayout> Of(SessionView session)
        => session.Stage.Active.Map(static region => region.Frame.Size).IfNone(session.Stage.Bounds.Size) switch {
            not { Width: > 0f and < float.PositiveInfinity, Height: >= 330f and < float.PositiveInfinity } => None,
            ({ Width: < 600f } or { Height: < 420f }) and var picture => Some(new StripLayout(picture.Width, session.Stage.Scale, 46f, 40f, 112f, 20f, 10f, 8f)),
            var picture => Some(new StripLayout(picture.Width, session.Stage.Scale, 64f, 58f, 168f, 36f, 70f, 14f)),
        };

    public StyleLength Margin(SolvedTheme theme) => new(float.Max(0f, Bottom - theme.Points(Gap.Float)));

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
                Rest = PanelInterface.Fixed(Rest) with { Min = new StyleLength(gallery ? Rest : 1f) },
                Chosen = new StyleLength(float.Clamp(workspace - hover - (count > 1 ? Rest + Spacing : 0f), Rest, Chosen)),
                Widths = gallery ? FramePolicy.Preserved : FramePolicy.Adaptive,
                Hovered = new StyleLength(!gallery && selected ? 0f : hover),
                Magnified = new StyleLength(63f),
                Neighbours = [new StyleLength(35f), new StyleLength(20f)],
                Spacing = new StyleLength(Spacing),
                DenseGap = new StyleLength(1f),
                CaptionMin = new StyleLength(Rest),
                CaptionAlignment = UnitPoint.BottomLeading,
            },
            Width = PanelInterface.Fixed(float.Max(1f, workspace)),
            Height = Sizing.Content,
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
        Fills = Seq<Paint>(new ColorValue.Ink(Ink.Strong) { Alpha = Fraction.Create(0.14f) }),
    };
    private static readonly StyleSheet s_film = new([
            (s_surface, ViewStyle.Unpainted with {
                Lengths = [
                    (LengthProperty.Radius, new StyleLength(4f)), (LengthProperty.Inset, new StyleLength(StripLayout.Inset)),
                    (LengthProperty.Gap, new StyleLength(StripLayout.Inset)),
                ],
                Transition = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(420), Easing.Validated(0.32d, 0.72d, 0.2d, 1d).ThrowIfFail()),
            }),
            (s_end, new ViewStyle { Lengths = [(LengthProperty.Gap, new StyleLength(StripLayout.EndGap))] }),
            (StyleRole.Button, ViewStyle.Unpainted with {
                Lengths = [(LengthProperty.Inset, new StyleLength(0f)), (LengthProperty.Extent, new StyleLength(16f))],
                Text = Overlays.StripInk,
                Transition = PanelInterface.Move,
                States = [(StyleState.Chosen, s_lit), (StyleState.Primary, s_lit), (StyleState.Hovered, s_lit)],
            }),
            (StyleRole.Card, ViewStyle.Unpainted with {
                Transition = PanelInterface.Move,
                Clips = true,
                Lengths = [(LengthProperty.Radius, new StyleLength(2f))],
                States = [
                    (StyleState.Muted, new ViewStyle { Opacity = Fraction.Create(0.28f) }),
                    (StyleState.Refused, new ViewStyle {
                        Strokes = Seq(new Stroke(new ColorValue.Fixed(new Unicolour("#FF6242")))),
                        Lengths = [(LengthProperty.Stroke, new StyleLength(1.5f))],
                    }),
                ],
            }),
            (s_selection, ViewStyle.Unpainted with {
                Strokes = Seq(new Stroke(Overlays.White with { Alpha = Fraction.Create(0.88f) })),
                Lengths = [(LengthProperty.Stroke, new StyleLength(1f)), (LengthProperty.Radius, new StyleLength(2f))],
            }),
            (StyleRole.OverlayCaption, ViewStyle.Unpainted with {
                Text = Overlays.White,
                Lengths = [(LengthProperty.Inset, new StyleLength(5f))],
                Fills = Seq<Paint>(new Paint.Gradient(new ColorRamp.Smooth([
                    new RampStop(Overlays.Black.Color.WithAlpha(0d), Fraction.Create(0.4f)),
                    new RampStop(Overlays.Black.Color.WithAlpha(0.62d), Fraction.MaxValue),
                ]), new GradientShape.Linear(90f))),
            }),
    ]);

    public static Pane<Workspace> Pane { get; } = new("Strip", new Place.Floating(UnitPoint.Bottom) { Region = Region.Active }) {
        Groups = [],
        Composed = Some<Func<Snapshot<Workspace>, SessionView, SolvedTheme, Seq<Group<Workspace>>>>(static (snapshot, session, theme) =>
            snapshot.Targets.Head.Bind(workspace => workspace.Strip(session).Bind(content => StripLayout.Of(session).Map(layout =>
                new Group<Workspace>(Row.Show<Workspace>(Label(content), _ => Film(workspace, content, layout, snapshot, session, theme)))))).ToSeq()),
        Style = StyleRole.Flex,
        Tier = Tier.Strip,
        Shown = static (workspace, session) => workspace.Strip(session).IsSome,
    };

    // --- [PRESENTATION]

    private static View.Layers Film(Workspace workspace, StripContent content, StripLayout layout, Snapshot<Workspace> snapshot, SessionView session, SolvedTheme theme)
        => new(content switch {
            StripContent.Levels => new View.Flex(PhysicalAxis.Horizontal, ToneScope.Rows(workspace, layout.Levels(theme, workspace.View.Scope)).Map(row => row.Button(snapshot))) {
                Style = new(s_surface) { Rules = s_film }, Align = UnitPoint.Center, Gap = Gap.Row,
            },
            StripContent.Run => Surfaced(layout, snapshot, Views(workspace, QueueSession.RunEntries, snapshot, layout.Available / layout.Height), [], []),
            StripContent.Views when session.Tool == PanelInterface.Views => Surfaced(layout, snapshot, Views(workspace, ViewRows.Entries, snapshot), [Every], [Add]),
            StripContent.Views => Surfaced(layout, snapshot, Views(workspace, ViewRows.Entries, snapshot), Modes(workspace.PictureStrip, views: true), [Every, Add]),
            StripContent.Bands { Source: StripSource.Strengths source } when new TestStrip(source).Bands(workspace).Strict() is { IsEmpty: false } bands
                => Surfaced(layout, snapshot, Strengths(workspace, layout, source, bands, snapshot.Hovered), Modes(source), [Lay(source), Every]),
            StripContent.Bands => Surfaced(layout, snapshot, Looks(workspace, layout, snapshot.Hovered),
                Modes(new StripSource.Looks()), [Lay(new StripSource.Looks()), Styles], captions: true),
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
                View button = action.Button(snapshot, label ? LabelPresentation.Labeled : LabelPresentation.IconOnly);
                return button with {
                    Width = label ? Sizing.Fill : PanelInterface.Fixed(Edge),
                    Height = PanelInterface.Fixed((layout.Height - StripLayout.EndGap) / 2f),
                };
            })) { Style = s_end, Height = PanelInterface.Fixed(layout.Height) };
    }

    // --- [COMMANDS]

    internal static Seq<Row<Workspace>> Commands => [Lay(new StripSource.Looks()), Styles, Every];

    private static Seq<Command<Workspace>> Modes(StripSource picture, bool views = false)
        => Seq<(StripContent Mode, string Icon)>((new StripContent.Bands(picture), picture is StripSource.Strengths ? "Steps" : "Looks"), (new StripContent.Views(), "Views"))
            .Map<Command<Workspace>>(row => Row.Change<Workspace>(Label(row.Mode), held => {
                Workspace closed = held.CloseSheet();
                return closed with { View = closed.View with { ViewsStrip = row.Mode is StripContent.Views && !views, Preview = None } };
            }).Styled(icon: Overlays.IconFor(row.Icon)) with {
                Emphasis = (row.Mode is StripContent.Views) == views ? Emphasis.Primary : Emphasis.Standard,
            });

    private static string Label(StripContent content)
        => Wording.Write(LocalText.Culture, content switch {
            StripContent.Bands { Source: StripSource.Strengths } => "Strip.Steps",
            StripContent.Bands => "Strip.Looks",
            StripContent.Views => "Strip.Views",
            StripContent.Levels => "Strip.Levels",
            StripContent.Run => "Strip.Run",
        });

    private static Command<Workspace> Lay(StripSource source)
        => Row.Run<Workspace>(Wording.Write(LocalText.Culture, source is StripSource.Strengths ? "Strip.Steps" : "Strip.RenderLooks"),
            workspace => TestStrip.Open(workspace, source)).Styled(icon: Overlays.IconFor("Strip")) with {
            Help = Wording.Write(LocalText.Culture, source is StripSource.Strengths ? "Strip.CompareSteps" : "Strip.Compare"),
        };

    private static Command<Workspace> Styles
        => Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Strip.Styles"), static workspace => ViewportComparison.Open(workspace))
            .Styled(icon: Overlays.IconFor("Picture")) with {
            Help = Wording.Write(LocalText.Culture, "Views.CompareStyles"),
        };

    private static Command<Workspace> Every { get; } = Row.Change(Wording.Write(LocalText.Culture, "Strip.Every"), static (Workspace workspace) => workspace.Everywhere())
        .Styled(icon: Overlays.IconFor("Wall"));

    private static Command<Workspace> Add { get; } = ViewRows.AddView.Styled(icon: Overlays.IconFor("Add"));

    // --- [COLLECTIONS]

    private static CollectionView<TestBand> Looks(Workspace workspace, StripLayout layout, Option<Key> hover) {
        CultureInfo culture = LocalText.Culture;
        return Shelf(workspace, nameof(StripSource.Looks), TestStrip.LooksFor(workspace, workspace.View.Held<PictureTool.Sheet>().Bind(static sheet => sheet.Target), workspace.Looks.Stacks, culture).Strict(), hover,
            band => new Item<TestBand>(band.Label) {
                Note = band.Look.Bind(look => look.Description(culture)),
                Actions = band.Look.Map(Actions).IfNone([]),
            }.Styled(picture: workspace.Picture.Frame.Map<ItemPicture>(_ => Frame(RenderPicture.Thumbnail(workspace,
                band.Grade.Map(chain => chain.IfNone(workspace.Stack)), pixels: layout.Rendered(workspace)), band.Current))),
            Some<Func<TestBand, Edit<string>, IO<Unit>>>((band, edit) => band.Look.Filter(look => look.Location.IsSome && edit.Phase == EditPhase.Commit)
                .Map(look => IO.lift(edit.From(Some(look.Name))).Bind(name => LookLibrary.Edit(workspace.Document, look, held => held with { Name = name }))).IfNone(unitIO)));

        Seq<Command<TestBand>> Actions(Looks.Look.Stack held) => [
                    Row.Run<TestBand>(Wording.Write(culture, "Strip.Apply"), static band => band.Offered),
                    .. workspace.Chosen.Map(entry => Row.Run<TestBand>(Wording.Write(culture, "Strip.ThisView", ("view", entry.Label)),
                        _ => ViewRows.Dressed(workspace, entry.Id, Some(held)))).ToSeq(),
                    Row.Run<TestBand>(Wording.Write(culture, "Strip.CompareSteps"), _ => TestStrip.Open(workspace, new StripSource.LookSettings(held.Id))),
                    Row.Run<TestBand>(Wording.Write(culture, "Strip.Compare"), _ => TestStrip.Open(workspace, new StripSource.Looks(), Some(held.Id))),
                    Row.Run<TestBand>(Wording.Write(culture, "Strip.All"), _ => EffectGallery.ApplyLook(workspace, held, everyView: true)
                        >> workspace.Write(static live => live.Tooled(Some<PictureTool>(new PictureTool.Sheet())))),
                    Row.Run<TestBand>(Wording.Write(culture, "Strip.Copy"), _ =>
                        from page in FinishingPanel.Page(workspace, PanelInterface.Picture)
                        from applied in EffectGallery.ApplyLook(workspace, held)
                        from stack in DocumentGrade.WorkedStack(workspace.Document)
                        from drafted in Workspace.Write(workspace.Document, view => view with {
                            Preview = None, Naming = Some(new Looks.Look.Stack(Guid.CreateVersion7(), Wording.Write(culture, "Look.Copy", ("look", held.DisplayName(culture))),
                                RenderSettingsSource.Stored, stack) { Controls = held.Controls }),
                        })
                        select unit),
                    Row.Run<TestBand>(Wording.Write(culture, "Look.Export"), _ => GradeCommands.Export(workspace.Document, held)),
                    .. Writable(held),
        ];

        Seq<Command<TestBand>> Writable(Looks.Look.Stack held)
            => held.Location.Match<Seq<Command<TestBand>>>(Some: current => [
                    Row.Run<TestBand>(Wording.Write(culture, "Look.Rename"), _ => FinishingPanel.Interface.Ask(workspace.Document,
                            new Question<string>(Wording.Write(culture, "Look.Rename"), held.Name) { Accept = Wording.Write(culture, "Look.Rename") },
                            name => LookLibrary.Edit(workspace.Document, held, look => look with { Name = name }))),
                    Row.Run<TestBand>(Wording.Write(culture, "Look.MoveTo"), _ => FinishingPanel.Interface.Ask(workspace.Document,
                        new Question<PresetLocation>(Wording.Write(culture, "Look.MoveTo"), current,
                            new Group<PresetLocation>(LookRows.Placed<PresetLocation>(Wording.Write(culture, "Command.Place"), workspace.Looks, static (_, place) => place))),
                        place => LookLibrary.Edit(workspace.Document, held, look => look with { Location = place }))),
                    Row.Run<TestBand>(Wording.Write(culture, "Look.Delete"), _ => LookLibrary.Delete(workspace.Document, held)) with { Emphasis = Emphasis.Destructive },
        ], None: static () => []);
    }

    private static CollectionView<QueuedRender> Views(Workspace workspace, Items<Workspace, QueuedRender> views,
        Snapshot<Workspace> snapshot, float aspect = 0f) {
        Seq<QueuedRender> entries = views.Member.Read(workspace).IfNone([]).Filter(entry => views.Holds(workspace, entry)).Strict();
        bool weighted = views.Weight.IsSome;
        RunTimeline timeline = workspace.Run.Timeline(entries, DarkroomPlugIn.Now, weighted ? TimelinePhase.Run : TimelinePhase.Plan);
        Option<Guid> active = weighted ? workspace.View.Entry || workspace.Run.Rendering
            : workspace.View.Entry || entries.Find(entry => entry.Id == workspace.Picture.SourceId).Map(static entry => entry.Id)
            || entries.Find(entry => entry.View == RenderView.Active && !workspace.Run.Kept.ContainsKey(entry.Id)).Map(static entry => entry.Id);
        HashMap<Guid, float> spans = weighted ? timeline.Weights : [];
        float total = Enumerable.Sum(spans.Values);
        Item<QueuedRender> Face(QueuedRender entry) {
            Item<QueuedRender> item = views.Face(workspace, entry);
            Item<QueuedRender> face = item with {
                Name = Overlays.CameraName(workspace, Some(entry)),
                Progress = item.Progress.Filter(static progress => progress is Progress.Failed),
                Omitted = ViewTimeline.Excluded(workspace, entry),
            };
            int cells = spans.Find(entry.Id).Filter(_ => total > 0f && entry.Frames > 1)
                .Map(width => int.Min(entry.Frames, int.CreateSaturating(float.Ceiling(aspect * width / total)))).IfNone(1);
            return cells <= 1 ? face : face.Styled(picture: Some<ItemPicture>(new ItemPicture.Drawn(new View.Flex(PhysicalAxis.Horizontal, toSeq(Range(0, cells))
                .Map(index => workspace.View with { Entry = Some(entry.Id), Moment = int.CreateChecked((long)index * (entry.Frames - 1) / (cells - 1)) })
                .Map(view => new LivePicture(ViewRows.Picture(workspace with { View = view }, entry)).Grown())) { Gap = Gap.Row })));
        }

        Option<AnimationSeries> finished = workspace.Chosen.Filter(entry => workspace.Run.JobOf(entry.Id)
            .Map(static job => job.Job.Saved >= job.Job.Frames).IfNone(() => workspace.Run.Kept.ContainsKey(entry.Id)))
            .Bind(static entry => entry.Series).Filter(static series => series.Count > 1);
        bool timed = weighted || finished.IsSome || timeline.Rows.Exists(row => ViewTimeline.Excluded(workspace, row.Entry) || row.Duration.IsSome);
        Key frames = views.Member.Key;
        Option<Key> selected = active.Map(static value => Item.KeyOf(value));
        CollectionView<QueuedRender> film = Frames(frames, entries, static entry => Item.KeyOf(entry.Id), selected, snapshot.Hovered,
            Face,
            entry => weighted ? ViewRows.Select(workspace, entry) : ViewRows.Stand(workspace, entry), static _ => unitIO,
            views.Renamed.Map<Func<QueuedRender, Edit<string>, IO<Unit>>>(rename => (entry, edit) => rename(workspace, entry, edit)));
        return film with {
            Weight = Conversions.Present<Func<QueuedRender, float>>(weighted, entry => spans[entry.Id]),
            Track = Conversions.Present<Func<Seq<(QueuedRender Item, float Start, float End)>, View>>(timed, layout =>
                ViewTimeline.Of(workspace, timeline, layout, frames, snapshot, selected, weighted, finished)),
        };
    }

    private static CollectionView<TestBand> Strengths(Workspace workspace, StripLayout layout, StripSource.Strengths source, Seq<TestBand> bands, Option<Key> hover) {
        Option<Effect> effect = workspace.Stack.Find(source.Effect);
        Option<UnitRect> crop = effect.Bind(held => StrengthCrop(workspace, layout, held));
        Option<string> name = effect.Map(static held => held.Kind.Name);
        return Shelf(workspace, nameof(StripSource.Strengths), bands, hover,
            band => new Item<TestBand>(name.Filter(_ => band.Current).Map(effect =>
                Wording.Write(LocalText.Culture, "Strip.Current", ("effect", effect), ("value", band.Label))).IfNone(band.Label)) {
                Actions = [
                    Row.Run<TestBand>(Wording.Write(LocalText.Culture, "Strip.Use", ("value", band.Label)), static held => held.Offered),
                    Row.Run<TestBand>(Wording.Write(LocalText.Culture, "Strip.CompareSteps"), _ => TestStrip.Open(workspace, source)),
                ],
            }.Styled(picture: band.Chain.Map<ItemPicture>(stack => Frame(RenderPicture.Thumbnail(workspace, stack, crop, layout.Rendered(workspace),
                effect.Exists(static held => held.Kind.Fine)), band.Current))));
    }

    private static CollectionView<TestBand> Shelf(Workspace workspace, string name, Seq<TestBand> bands, Option<Key> hover, Func<TestBand, Item<TestBand>> face,
        Option<Func<TestBand, Edit<string>, IO<Unit>>> rename = default)
        => Frames(new Key.Named(name), bands, static band => band.Id, bands.Find(static band => band.Current).Map(static band => band.Id), hover, face,
            band => IO.lift(band.Offered).Bind(static pick => pick).Ensuring(Preview(workspace, None)),
            band => Preview(workspace, band.Filter(held => workspace.ShowingModel || !held.Current).Bind(static held => held.Chain).Map<PicturePreview>(static stack => new PicturePreview.Chain(stack))), rename);

    private static ItemPicture.Drawn Frame(ItemPicture.Live picture, bool selected)
        => new(new View.Layers([
            new LivePicture(picture) { Rules = ImageRules.Default with { Fit = s_height } }.Grown(),
            .. selected ? Seq(new View.Layers { Style = s_selection }.Grown()) : [],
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
           select RenderPicture.PatchArea(frame.Extent, effect.Kind.Fine, EffectRows.Spot(workspace, effect), size, share: 0.62f);
}
