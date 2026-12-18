using System.Globalization;
using System.Numerics;
using Darkroom.Looks;
using Darkroom.Queue;
using NodaTime;
using NodaTime.Text;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record StripLayout(float Width, float Scale, float Height, float Rest, float Chosen, float Hovered, float Side, float Bottom) {
    public const float Inset = 6f;
    public const float BandShare = 0.34f;
    public const float End = 34f;
    public const float EndGap = 2f;
    public const float Timeline = 30f;
    public const float Needle = 8f;

    public float Available => float.Max(1f, Width - 2f * (Side + Inset));

    public SKSize Levels(SolvedTheme theme, ScopeKind scope)
        => new(float.Clamp(Available - 4f * (theme.Control + theme.Points(Gap.Row)), 1f, 560f),
            scope == ScopeKind.Histogram ? Height + theme.Control / 2f : Height + 2.5f * theme.Control);

    public static Option<StripLayout> Of(SessionView session)
        => session.Stage.Regions.Head.Map(static region => region.Frame.Size).IfNone(session.Stage.Bounds.Size) switch {
            not { Width: > 0f and < float.PositiveInfinity, Height: >= 330f and < float.PositiveInfinity } => None,
            ({ Width: < 600f } or { Height: < 420f }) and var picture => Some(new StripLayout(picture.Width, session.Stage.Scale, 42f, 35f, 104f, 28f, 10f, 8f)),
            var picture => Some(new StripLayout(picture.Width, session.Stage.Scale, 54f, 48f, 144f, 36f, 70f, 14f)),
        };

    public Metric Margin(SolvedTheme theme) => new Metric.Points(float.Max(0f, Bottom - theme.Points(Gap.Float)));

    public Option<SKSizeI> Rendered(DarkroomState room)
        => room.Picture.Frame.Map(static graded => graded.Camera.Pixels)
            .Filter(static pixels => pixels is { Width: > 0, Height: > 0 })
            .Map(pixels => {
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
        float room = gallery ? float.Min(budget, ideal) : budget;
        return collection with {
            Arrangement = new Arrangement.Frames {
                Height = DarkroomInterface.Fixed(Height),
                Rest = DarkroomInterface.Fixed(Rest) with { Limits = new Limits(new Metric.Points(gallery ? Rest : 1f), None) },
                Chosen = new Metric.Points(float.Clamp(room - (count > 1 ? Rest + Spacing : 0f), Rest, Chosen)),
                PreserveWidths = gallery,
                Hovered = new Metric.Points(!gallery && selected ? 0f : Hovered),
                Magnified = new Metric.Points(63f),
                Neighbours = [new Metric.Points(35f), new Metric.Points(20f)],
                Spacing = new Metric.Points(Spacing),
                DenseGap = new Metric.Points(1f),
                CaptionMin = new Metric.Points(Rest),
                CaptionAlignment = UnitPoint.BottomLeading,
            },
            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(float.Max(1f, room)), Sizing.Content),
        };
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DarkroomStrip {

    // --- [MEMBERS]

    private static readonly TimeSpan s_fillTime = TimeSpan.FromMilliseconds(300);
    private static readonly TimingCurve s_fillMotion = new TimingCurve.Eased(NodaTime.Duration.FromTimeSpan(s_fillTime),
        Easing.Validated(0.22d, 0.8d, 0.24d, 1d).ThrowIfFail());
    private static readonly TimingCurve s_bandMotion = new TimingCurve.Decay(NodaTime.Duration.FromSeconds(double.Log(0.5d) / (60d * double.Log(0.8d))));
    private static readonly StyleRole s_margin = new();
    private static readonly StyleRole s_surface = new();
    private static readonly StyleRole s_end = new();
    private static readonly Unicolour s_selected = new("#FFCE8C");
    private static readonly ViewStyle s_lit = ViewStyle.Unpainted with {
        Opacity = Fraction.MaxValue,
        Text = new ColorValue.Ink(Ink.Strong),
        Fills = Seq<Material>(new Material.Solid(new ColorValue.Ink(Ink.Strong) { Alpha = Fraction.Create(0.14f) })),
    };
    private static readonly StyleSheet s_film = new([
            (s_surface, DarkroomPanes.Frost with {
                Lengths = [
                    (StyleLength.Radius, new Metric.Points(4f)), (StyleLength.Inset, new Metric.Points(StripLayout.Inset)),
                    (StyleLength.Gap, new Metric.Points(StripLayout.Inset)),
                ],
                Transition = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(420), Easing.Validated(0.32d, 0.72d, 0.2d, 1d).ThrowIfFail()),
            }),
            (s_end, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(StripLayout.EndGap))] }),
            (StyleRole.Button, ViewStyle.Unpainted with {
                Lengths = [(StyleLength.Inset, new Metric.Points(0f)), (StyleLength.Extent, new Metric.Points(16f))],
                Text = DarkroomPanes.StripInk,
                Transition = DarkroomInterface.Move,
                States = [(StyleState.Chosen, s_lit), (StyleState.Primary, s_lit), (StyleState.Hovered, s_lit)],
            }),
            (StyleRole.Card, ViewStyle.Unpainted with {
                Transition = DarkroomInterface.Move,
                Clip = Clipping.Content,
                Lengths = [(StyleLength.Radius, new Metric.Points(2f))],
                States = [
                    (StyleState.Chosen, new ViewStyle {
                        Within = [(StyleRole.OverlayCaption, new ViewStyle {
                            Strokes = Seq(new Stroke(DarkroomPanes.White with { Alpha = Fraction.Create(0.86f) })),
                            Lengths = [(StyleLength.Stroke, new Metric.Points(1f)), (StyleLength.Radius, new Metric.Points(2f))],
                        })],
                    }),
                    (StyleState.Muted, new ViewStyle { Opacity = Fraction.Create(0.28f) }),
                    (StyleState.Refused, new ViewStyle {
                        Strokes = Seq(new Stroke(new ColorValue.Fixed(new Unicolour("#FF6242")))),
                        Lengths = [(StyleLength.Stroke, new Metric.Points(1.5f))],
                    }),
                ],
            }),
            (StyleRole.OverlayCaption, new ViewStyle {
                Text = DarkroomPanes.White,
                Lengths = [(StyleLength.Inset, new Metric.Points(5f))],
                Fills = Seq<Material>(new Material.Gradient(new ColorRamp.Smooth([
                    new Stop(DarkroomPanes.Black with { Alpha = Fraction.MinValue }, Fraction.Create(0.4f)),
                    new Stop(DarkroomPanes.Black with { Alpha = Fraction.Create(0.62f) }, Fraction.MaxValue),
                ]), new GradientShape.Linear(90f))),
            }),
    ]);

    public static Pane<DarkroomState> Pane { get; } = new("Strip", new Place.Floating(UnitPoint.Bottom) { Region = Region.Active },
        new Group<DarkroomState> {
            Content = static (snapshot, session, theme, _) => snapshot.Targets.Head.Bind(room => room.Strip(session).Bind(content => StripLayout.Of(session)
                .Map(layout => Seq<Row<DarkroomState>>(Row.Show<DarkroomState>(Label(content), _ => Film(room, content, layout, snapshot, session, theme)))))).IfNone([]),
        }) {
        Style = new(StyleRole.Flex),
        Tier = Tier.Strip,
        Shown = static (room, session) => room.Strip(session).IsSome,
    };

    // --- [FRAMES]

    private static View.Layers Film(DarkroomState room, StripContent content, StripLayout layout, Snapshot<DarkroomState> snapshot, SessionView session, SolvedTheme theme)
        => new(content switch {
            StripContent.Levels => new View.Flex(PhysicalAxis.Horizontal, ToneScope.Rows(room, layout.Levels(theme, room.View.Scope)).Map(row => Form.Button(row, snapshot))) {
                Style = new(s_surface) { Rules = s_film }, Align = UnitPoint.Center, Gap = Gap.Row,
            },
            StripContent.Night => Surfaced(layout, snapshot, Views(room, ViewRows.NightEntries, snapshot, layout.Available / layout.Height), [], []),
            StripContent.Views when session.Tool == DarkroomInterface.Views => Surfaced(layout, snapshot, Views(room, ViewRows.Entries, snapshot), [Every], [Add]),
            StripContent.Views => Surfaced(layout, snapshot, Views(room, ViewRows.Entries, snapshot), Modes(room.PictureStrip, views: true), [Every, Add]),
            StripContent.Strengths { Source: var source } when new TestStrip(source).Bands(room).Strict() is { IsEmpty: false } bands
                => Surfaced(layout, snapshot, Strengths(room, layout, source, bands, snapshot.Hovered), Modes(content), [Lay(source), Every]),
            StripContent.Looks or StripContent.Strengths => Surfaced(layout, snapshot, Looks(room, layout, snapshot.Hovered),
                Modes(new StripContent.Looks()), [Lay(new StripSource.Looks()), Styles], captions: true),
        }) {
            Style = new(s_margin) { Rules = new([(s_margin, ViewStyle.Unpainted with { Lengths = [(StyleLength.Inset, layout.Margin(theme))] })]) },
        };

    private static View Surfaced<T>(StripLayout layout, Snapshot<DarkroomState> snapshot, CollectionView<T> collection,
        Seq<Command<DarkroomState>> left, Seq<Command<DarkroomState>> right, bool captions = false) where T : notnull {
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
            View Fixed(View end) => end with { BoxSizing = end.BoxSizing with { Width = DarkroomInterface.Fixed(InnerWidth(Shelf(end))) } };
        });

        View.Flex Shelf(params Seq<View> contents) => new(PhysicalAxis.Horizontal, contents) {
            Style = new(s_surface) { Rules = s_film },
        };

        View.Flex End(Seq<Command<DarkroomState>> actions, bool labels)
            => new(PhysicalAxis.Vertical, actions.Map(action => {
                bool label = labels || action.Icon.IsNone;
                View button = Form.Button(action with { Help = action.Help || action.Name, Name = label ? action.Name : None, Icon = action.Icon }, snapshot);
                return button with {
                    Key = action.Key,
                    Spoken = button.Spoken with { Label = action.Name },
                    BoxSizing = new BoxSizing(label ? Sizing.Fill : DarkroomInterface.Fixed(Edge), DarkroomInterface.Fixed((layout.Height - StripLayout.EndGap) / 2f)),
                };
            })) { Style = new(s_end), BoxSizing = new BoxSizing(Sizing.Content, DarkroomInterface.Fixed(layout.Height)) };
    }

    private static Seq<Command<DarkroomState>> Modes(StripContent picture, bool views = false)
        => Seq<(StripContent Mode, string Icon)>((picture, picture is StripContent.Strengths ? "Steps" : "Looks"), (new StripContent.Views(), "Views"))
            .Map<Command<DarkroomState>>(row => Row.Change<DarkroomState>(Label(row.Mode), held => held with {
                View = (held.Walled ? held.ShutWall().View : held.View) with {
                    ViewsStrip = row.Mode is StripContent.Views && !views,
                    Preview = None,
                },
            }) with {
                Icon = DarkroomPanes.IconFor(row.Icon),
                Emphasis = (row.Mode is StripContent.Views) == views ? Emphasis.Primary : Emphasis.Standard,
            });

    private static string Label(StripContent content)
        => DarkroomWords.Write(LocalText.Culture, content switch {
            StripContent.Looks => "Strip.Looks",
            StripContent.Strengths => "Strip.Steps",
            StripContent.Views => "Strip.Views",
            StripContent.Levels => "Strip.Levels",
            StripContent.Night => "Strip.Night",
        });

    private static Command<DarkroomState> Lay(StripSource source)
        => Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, source is StripSource.Strengths ? "Strip.Steps" : "Strip.RenderLooks"),
            room => DarkroomState.Write(room.Document, view => {
                DarkroomState live = room with { View = view };
                TestStrip strip = new(source);
                return (live.Walled ? live.ShutWall() : live).Tooled(Some<PictureTool>(new PictureTool.Strip(
                    source is StripSource.Looks ? strip.AtLook(live, SelectedLook(live)) : strip))).View;
            })) with {
            Icon = DarkroomPanes.IconFor("Strip"),
            Help = DarkroomWords.Write(LocalText.Culture, source is StripSource.Strengths ? "Strip.CompareSteps" : "Strip.Compare"),
        };

    private static Command<DarkroomState> Styles
        => Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Strip.Styles"), static room => ViewportComparison.Open(room)) with {
            Icon = DarkroomPanes.IconFor("Picture"),
            Help = DarkroomWords.Write(LocalText.Culture, "Views.CompareStyles"),
        };

    private static Command<DarkroomState> Every { get; } = Row.Change(DarkroomWords.Write(LocalText.Culture, "Strip.Every"), static (DarkroomState room) =>
        room.Walled ? room.ShutWall() : room with { View = room.View with { Preview = None, Wall = new WallState.Every(room.View.Wall.Seen) } }) with {
        Icon = DarkroomPanes.IconFor("Wall"),
    };

    private static Command<DarkroomState> Add { get; } = ViewRows.AddView with { Icon = DarkroomPanes.IconFor("Add") };

    // --- [LOOKS]

    private static CollectionView<Option<Looks.Look.Stack>> Looks(DarkroomState room, StripLayout layout, Option<Key> hover) {
        CultureInfo culture = LocalText.Culture;
        Option<Guid> active = SelectedLook(room);
        Key original = new Key.Named(nameof(PictureReading.Frame));
        Seq<Option<Looks.Look.Stack>> saved = room.Looks.Stacks.Map(static look => Some(look));
        Seq<Option<Looks.Look.Stack>> cards = active.IsSome ? saved : [None, .. saved];
        Key Identity(Option<Looks.Look.Stack> item) => item.Map(static look => DarkroomInterface.KeyOf(look.Id)).IfNone(original);
        return Frames(
            new Key.Named(nameof(StripContent.Looks)), cards, Identity, active.Map(DarkroomInterface.KeyOf) || Some(original), hover,
            Face,
            item => item.Map(look => ChooseLook(room, look)).IfNone(() => DarkroomState.Write(room.Document,
                static view => view with { ModelReference = None, Preview = None })),
            item => Preview(room, item.Flatten().Filter(held => room.ShowingModel || active != Some(held.Id))
                .Bind(look => room.Picture.Frame.Bind(frame => LookLibrary.ForFrame(look, room.Stack, frame).ToOption()))
                .Map<PicturePreview>(static stack => new PicturePreview.Chain(stack)) ||
                Conversions.Present<PicturePreview>(room.ShowingModel && item.Exists(static look => look.IsNone), new PicturePreview.Chain(room.Stack))),
            Some<Func<Option<Looks.Look.Stack>, Edit<string>, IO<Unit>>>((item, edit) => item.Filter(look => look.Place.Writable && edit.Phase == EditPhase.Commit)
                .Map(look => IO.lift(edit.From(Some(look.Name))).Bind(name => EditLook(room, new LookEdit.Renamed(look.Id, name)))).IfNone(unitIO)));

        Item<Option<Looks.Look.Stack>> Face(Option<Looks.Look.Stack> item) => new(item.Map(look => look.DisplayName(culture))
            .IfNone(() => DarkroomWords.Write(culture, room.Stack == EffectChain.Empty ? "Light.AsRendered" : "Strip.Edits"))) {
            Picture = room.Picture.Frame.Map<ItemPicture>(frame => {
                Fin<EffectChain> grade = item.Map(look => LookLibrary.ForFrame(look, room.Stack, frame)).IfNone(room.Stack);
                return new ItemPicture.Live((frame, room.Picture.Revision, grade), size => RenderPicture.Frame(
                    PictureCache.Of(room.Document), room, grade, None, layout.Rendered(room).IfNone(size)));
            }),
            Note = item.Bind(look => look.Description(culture)),
            Actions = item.Map(Actions).IfNone([]),
        };

        Seq<Command<Option<Looks.Look.Stack>>> Actions(Looks.Look.Stack held) => [
                    Row.Run<Option<Looks.Look.Stack>>(DarkroomWords.Write(culture, "Strip.Apply"), _ => ChooseLook(room, held)),
                    Row.Run<Option<Looks.Look.Stack>>(DarkroomWords.Write(culture, "Strip.Compare"), _ => DarkroomState.Write(room.Document, view =>
                        (room with { View = view }).ShutWall().Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Looks()).AtLook(room, Some(held.Id))))).View)),
                    Row.Run<Option<Looks.Look.Stack>>(DarkroomWords.Write(culture, "Strip.All"), _ => ApplySharedLook(room, held) >> DarkroomState.Write(room.Document, view =>
                        view with { Preview = None, Wall = new WallState.Every(view.Wall.Seen) })),
                    Row.Run<Option<Looks.Look.Stack>>(DarkroomWords.Write(culture, "Strip.Copy"), _ =>
                        from page in ViewRows.Page(room, DarkroomInterface.Picture)
                        from applied in ApplySharedLook(room, held)
                        from snapshot in DarkroomSnapshot.Read(room.Document)
                        from drafted in DarkroomState.Write(room.Document, view => view with {
                            Preview = None, Naming = Some(LookDraft.Of(DarkroomWords.Write(culture, "Look.Copy", ("look", held.DisplayName(culture))),
                                LookPlace.Document, snapshot.Stack)),
                        })
                        select unit),
                    Row.Run<Option<Looks.Look.Stack>>(DarkroomWords.Write(culture, "Look.Export"), _ => DarkroomCommands.Export(room.Document, held)),
                    .. Writable(held),
        ];

        Seq<Command<Option<Looks.Look.Stack>>> Writable(Looks.Look.Stack held)
            => held.Place.Writable ? [
                    Row.Run<Option<Looks.Look.Stack>>(DarkroomWords.Write(culture, "Look.Rename"), _ => DarkroomPanel.Asked(room.Document,
                            new Question<string>(DarkroomWords.Write(culture, "Look.Rename"), held.Name) { Accept = DarkroomWords.Write(culture, "Look.Rename") },
                            name => EditLook(room, new LookEdit.Renamed(held.Id, name)))),
                    Row.Run<Option<Looks.Look.Stack>>(DarkroomWords.Write(culture, "Look.MoveTo"), _ => DarkroomPanel.Asked(room.Document,
                        new Question<LookPlace>(DarkroomWords.Write(culture, "Look.MoveTo"), held.Place,
                        new Group<LookPlace>(Row.Choose<LookPlace, LookPlace>(DarkroomWords.Write(culture,
                            "Command.Place"), _ => room.Looks.SavePlaces, static (_, place) => place) with {
                            Face = static (_, place) => new Item<LookPlace>(DarkroomWords.Place(place, LocalText.Culture)),
                        })), place => EditLook(room, new LookEdit.Moved(held.Id, place)))),
                    Row.Run<Option<Looks.Look.Stack>>(DarkroomWords.Write(culture, "Look.Delete"), _ => EditLook(room,
                        new LookEdit.Deleted(held.Id))) with { Emphasis = Emphasis.Destructive },
        ] : [];
    }

    private static IO<Unit> ChooseLook(DarkroomState room, Looks.Look.Stack look) {
        CultureInfo culture = LocalText.Culture;
        Option<Guid> shared = room.BaseLook.Map(static held => held.Id);
        IO<Unit> chosen = room.View.Wall is WallState.Every { Target.IsSome: true } wall
            ? RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(
                DarkroomWords.Write(culture, "Undo.View.Look",
                    ("view", room.Queue.Entries.Find(entry => wall.Target == Some(entry.Id)).Map(static entry => entry.Label).IfNone(room.Now.Label)),
                    ("look", look.DisplayName(culture))),
                queue => queue.Entries.Find(entry => wall.Target == Some(entry.Id))
                    .ToFin(Fault.Of(DarkroomReason.Missing, wall.Target))
                    .Map(entry => queue.Replaced(entry with { Look = Conversions.Present(shared != Some(look.Id), look.Id) }))))
            : when(shared != Some(look.Id) || room.LookChanged, ApplySharedLook(room, look)).As();
        return (chosen >> DarkroomState.Write(room.Document, static view => view with { ModelReference = None })).Ensuring(Preview(room, None));
    }

    private static IO<Unit> ApplySharedLook(DarkroomState room, Looks.Look.Stack look)
        => LookLibrary.Apply(room.Document, look, DarkroomWords.AppliedLook(look.DisplayName(LocalText.Culture), LocalText.Culture));

    private static Option<Guid> SelectedLook(DarkroomState room)
        => (room.View.Wall is WallState.Every { Target.IsSome: true } wall
            ? wall.Target.Bind(id => room.Queue.Entries.Find(entry => entry.Id == id)).Bind(static entry => entry.Look)
            : None) || room.BaseLook.Filter(_ => !room.LookChanged).Map(static look => look.Id);

    private static IO<Unit> EditLook(DarkroomState room, LookEdit edit) => LookLibrary.Edit(room.Document, edit, DarkroomWords.Undo(edit, room.Looks, LocalText.Culture));

    private static CollectionView<QueuedRender> Views(DarkroomState room, Items<DarkroomState, QueuedRender> views,
        Snapshot<DarkroomState> snapshot, float aspect = 0f) {
        Seq<QueuedRender> entries = views.Member.Read(room).IfNone([]).Filter(entry => views.Holds(room, entry)).Strict();
        Option<Guid> active = views.Weight.IsSome ? room.Run.Rendering
            : room.View.Entry || entries.Find(entry => entry.Id == room.Picture.SourceId).Map(static entry => entry.Id)
            || entries.Find(entry => entry.View is RenderView.Active && !room.Run.Kept.Exists(id => id == entry.Id)).Map(static entry => entry.Id);
        HashMap<Guid, float> spans = views.Weight.Map(measure => toHashMap(entries.Map(entry => (entry.Id, measure(room, entry))))).IfNone([]);
        float total = Enumerable.Sum(spans.Values);
        Item<QueuedRender> Face(QueuedRender entry) {
            Item<QueuedRender> item = views.Face(room, entry);
            Item<QueuedRender> face = item with {
                Name = DarkroomPanes.CameraName(room, Some(entry)),
                Progress = item.Progress.Filter(static progress => progress is Progress.Failed),
                Omitted = !entry.Active || room.View.LeftOut.Contains(entry.Id),
            };
            int cells = spans.Find(entry.Id).Filter(_ => total > 0f && entry.Frames > 1)
                .Map(width => int.Min(entry.Frames, int.CreateSaturating(float.Ceiling(aspect * width / total)))).IfNone(1);
            return cells <= 1 ? face : face with {
                Picture = Some<ItemPicture>(new ItemPicture.Drawn(new View.Flex(PhysicalAxis.Horizontal, toSeq(Range(0, cells))
                    .Map(index => room.View with { Entry = Some(entry.Id), Moment = int.CreateChecked((long)index * (entry.Frames - 1) / (cells - 1)) })
                    .Map(view => new LivePicture(ViewRows.Picture(room with { View = view }, entry)).Grown())) { Gap = Gap.Row })),
            };
        }

        Option<Queue.Series> finished = room.Chosen.Filter(entry => room.Run.TakeOf(entry.Id)
            .Map(take => take.Frames.Count >= entry.Frames).IfNone(() => room.Run.Kept.Exists(id => id == entry.Id)))
            .Bind(static entry => entry.Series).Filter(static series => series.Count > 1);
        bool timed = views.Weight.IsSome || finished.IsSome || entries.Exists(entry => Excluded(room, entry) || room.Run.Time(entry).IsSome);
        Key frames = views.Member.Key;
        CollectionView<QueuedRender> film = Frames(frames, entries, static entry => DarkroomInterface.KeyOf(entry.Id), active.Map(DarkroomInterface.KeyOf), snapshot.Hovered,
            Face,
            entry => ViewRows.Stand(room, entry), static _ => unitIO,
            views.Renamed.Map<Func<QueuedRender, Edit<string>, IO<Unit>>>(rename => (entry, edit) => rename(room, entry, edit)));
        return film with {
            Chosen = views.Weight.IsSome ? film.Chosen.Map(static selected => selected with { Settable = false }) : film.Chosen,
            Weight = views.Weight.Map<Func<QueuedRender, float>>(_ => entry => spans[entry.Id]),
            Track = Conversions.Present<Func<Seq<(QueuedRender Item, float Start, float End)>, View>>(timed, layout =>
                views.Weight.IsSome ? NightTrack(room, layout, snapshot.Format.Culture)
                    : finished.Map(series => SunTrack(series, Property.Of(static (DarkroomState state) => state.View.Moment).In(snapshot),
                        frames, snapshot.Format.Culture, layout[^1].End))
                        .IfNone(() => DurationTrack(room, layout, frames, snapshot.Format.Culture, snapshot.Hovered || active.Map(DarkroomInterface.KeyOf)))),
        };
    }

    // --- [STRENGTHS]

    private static CollectionView<TestBand> Strengths(DarkroomState room, StripLayout layout, StripSource.Strengths source, Seq<TestBand> bands, Option<Key> hover) {
        Option<UnitRect> crop = room.Picture.Reaches.Find(source.Effect).Filter(static reach => reach.Peak > 0f).Map(static reach => Crop(reach.Place, 0.62f));
        Option<string> name = room.Stack.Find(source.Effect).Map(static effect => effect.Kind.Name);
        return Frames(new Key.Named(nameof(StripContent.Strengths)), bands, static band => band.Id,
            bands.Find(static band => band.Current).Map(static band => band.Id), hover,
            band => new Item<TestBand>(name.Filter(_ => band.Current).Map(effect =>
                DarkroomWords.Write(LocalText.Culture, "Strip.Current", ("effect", effect), ("value", band.Label))).IfNone(band.Label)) {
                Actions = [
                    Row.Run<TestBand>(DarkroomWords.Write(LocalText.Culture, "Strip.Use", ("value", band.Label)), held => held.Pick(room)),
                    Row.Run<TestBand>(DarkroomWords.Write(LocalText.Culture, "Strip.CompareSteps"), _ => DarkroomState.Write(room.Document, view =>
                        view with { Preview = None, Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(source))) })),
                ],
                Picture = band.Chain.Map<ItemPicture>(stack => new ItemPicture.Live((room.Picture.Frame, room.Picture.Revision, stack, band.Current, crop),
                    size => RenderPicture.Frame(PictureCache.Of(room.Document), room, stack,
                        band.Current ? None : crop, layout.Rendered(room).IfNone(size)))),
            },
            band => IO.lift(band.Pick(room)).Bind(static run => run).Ensuring(Preview(room, None)),
            band => Preview(room, band.Filter(static held => !held.Current).Bind(static held => held.Chain).Map<PicturePreview>(static stack => new PicturePreview.Chain(stack))));
    }

    private static CollectionView<T> Frames<T>(Key key, Seq<T> items, Func<T, Key> identify, Option<Key> active,
        Option<Key> hover, Func<T, Item<T>> face, Func<T, IO<Unit>> pick, Func<Option<T>, IO<Unit>> preview,
        Option<Func<T, Edit<string>, IO<Unit>>> rename = default) where T : notnull {
        string name = key.Identifier;
        Selection current = new Selection.One(active);
        return new CollectionView<T>(
            new Bound<Seq<T>>(key, name, Some(items), static _ => unitIO), face, identify) {
            Key = key,
            Hover = hover,
            Ordered = false,
            Removable = false,
            Chosen = Some(new Bound<Selection>(key, name, Some(current),
                edit => edit.Phase == EditPhase.Commit
                    ? IO.lift(edit.Change(current)).Bind(next => next.Lead.Bind(id => items.Find(item => identify(item) == id)).Map(pick).IfNone(unitIO))
                    : unitIO) { Settable = true }),
            Hovered = Some(preview),
            Renamed = rename,
        };
    }

    private static IO<Unit> Preview(DarkroomState room, Option<PicturePreview> preview) => DarkroomState.Write(room.Document, view => view with { Preview = preview });

    private static UnitRect Crop(UnitPoint at, float span) {
        Vector2 from = Vector2.Clamp(at.Vector - new Vector2(span / 2f), Vector2.Zero, new Vector2(1f - span));
        return new(UnitPoint.Clamped(from), UnitPoint.Clamped(from + new Vector2(span)));
    }

    // --- [TIMELINE]

    private static View.Flex NightTrack(DarkroomState room, Seq<(QueuedRender Item, float Start, float End)> spans, CultureInfo culture) {
        RunReading run = room.Run;
        float width = spans[^1].End;
        PlotPlane.Cartesian plane = PlotPlane.Cartesian.Unit;
        Seq<Pinned> bars = spans.Bind(span => {
            Fraction share = run.TakeOf(span.Item.Id).Map(take => Fraction.Clamped((float)take.Frames.Count / span.Item.Frames)).IfNone(Fraction.MinValue);
            Pinned bar = new(new Vector2(span.Start / width, 0.375f), ViewRows.Bar(room, span.Item, Sizing.Fill, share, run.Rendering)) {
                Span = new Vector2((span.End - span.Start) / width, 0.25f),
            };
            return run.Rendering == Some(span.Item.Id)
                ? Seq(bar, new Pinned(new Vector2(float.Lerp(span.Start, span.End, (float)share) / width, 0.5f), new View.Layers {
                    BoxSizing = new BoxSizing(DarkroomInterface.Fixed(StripLayout.Needle), DarkroomInterface.Fixed(StripLayout.Needle)),
                    Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Shape = new Shape.Capsule() })]) },
                }) { Align = UnitPoint.Center })
                : Seq(bar);
        });
        Option<Instant> start = run.Work.Bind(static item => item.Checkpoint).Map(static progress => progress.Started);
        Option<Instant> finish = run.Estimate.Bind(static estimate => estimate.Prediction).Map(static prediction => prediction.Finish);
        DateTimeZone zone = DarkroomPlugIn.Zone;
        Pinned Label(Instant instant, float x, UnitPoint align)
            => new(new Vector2(x, 0.5f), new View.Text(DarkroomWords.FormatClock(instant, zone, culture)) { Role = TypeRole.Note }) { Align = align };
        Seq<Pinned> hours = (from first in start
                             from last in finish
                             where last > first
                             from domain in AxisRange.Validated(0f, (float)(last - first).TotalSeconds).ToOption()
                             from clock in Axis.Time.Validated(domain, first, zone).ToOption()
                             let space = 60f / width
                             select clock.Ticks(space).Filter(tick => tick.Major && tick.Value / domain.Span > space && tick.Value / domain.Span < 1f - space)
                                 .Map(tick => Label(first + NodaTime.Duration.FromSeconds(tick.Value), tick.Value / domain.Span, UnitPoint.Center))).IfNone([]);
        return new View.Flex(PhysicalAxis.Vertical,
            new View.Plotted(plane, bars) { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(StripLayout.Needle)) },
            new View.Plotted(plane, [
                .. start.Map(first => Label(first, 0f, UnitPoint.Leading)).ToSeq(),
                .. hours,
                .. finish.Map(last => Label(last, 1f, UnitPoint.Trailing)).ToSeq(),
            ]) { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(StripLayout.Timeline - StripLayout.Needle)) }) { Gap = Gap.Row };
    }

    private static View SunTrack(Queue.Series series, Bound<int> moment, Key frames, CultureInfo culture, float width) {
        AxisRange domain = AxisRange.Validated(-0.5f, series.Count - 0.5f).ThrowIfFail();
        int index = int.Clamp(moment.Value.IfNone(0), 0, series.Count - 1);
        Option<string> time = series.Sun.Bind(window => window.Frames.At(index))
            .Map(at => LocalTimePattern.Create("HH:mm", culture).Format(at.TimeOfDay));
        return Track(frames, new Axis.Linear(domain) { Notation = new Notation.Number(0) },
            toSeq(Range(0, series.Count)).Map(value => ((Key)new Key.Ordinal((uint)value),
                (Cue)new Cue.Point(value) { Role = value <= index ? StyleRole.Accent : StyleRole.Well },
                (View)new View.Layers { BoxSizing = new BoxSizing(DarkroomInterface.Fixed(float.Max(1f, width / series.Count - 2f)), DarkroomInterface.Fixed(2f)) }))) with {
            Playhead = Some(moment.Focused(static value => Some((float)value), (_, moved) =>
                int.Clamp(int.CreateSaturating(float.Round(moved, MidpointRounding.AwayFromZero)), 0, series.Count - 1))),
            Ends = Some((time.IfNone(() => DarkroomWords.Write(culture, "Strip.Views")),
                DarkroomWords.Write(culture, "Run.RowFrame", ("current", index + 1), ("total", series.Count)))),
        };
    }

    private static bool Excluded(DarkroomState room, QueuedRender entry)
        => !entry.Active || room.View.LeftOut.Contains(entry.Id) || room.Run.Skipped(entry.Id).IsSome || room.Run.Missing(entry.Id).IsSome;

    private static View DurationTrack(DarkroomState room, Seq<(QueuedRender Item, float Start, float End)> spans, Key frames, CultureInfo culture, Option<Key> hover) {
        bool overview = spans.Count > 12;
        AxisRange domain = AxisRange.Validated(0f, spans[^1].End).ThrowIfFail();
        Option<Key> chosen = hover.Filter(key => spans.Exists(span => DarkroomInterface.KeyOf(span.Item.Id) == key)) || room.View.Entry.Map(DarkroomInterface.KeyOf);
        Seq<(QueuedRender Item, Key Key, Option<NodaTime.Duration> Time, bool Away, AxisRange Span)> timings = spans.Map(span => (
            span.Item, Key: DarkroomInterface.KeyOf(span.Item.Id),
            Time: room.Run.Time(span.Item),
            Away: Excluded(room, span.Item),
            Span: AxisRange.Validated(span.Start, span.End).ThrowIfFail())).Strict();
        Option<Guid> selected = chosen.Bind(static key => DarkroomInterface.IdOf(key).ToOption());
        Seq<(Key Key, Cue Cue, View Face)> bars = timings.Map(row => {
            Option<string> label = !row.Item.Active ? Some(DarkroomWords.Write(culture, "Views.Off"))
                : row.Away ? Some(DarkroomWords.Write(culture, "Views.LeftOut"))
                : row.Time.Map(time => DarkroomWords.FormatSpan(time, culture));
            Sizing width = DarkroomInterface.Fixed(row.Span.Span);
            View bar = ViewRows.Bar(room, row.Item, width, row.Away ? Fraction.MinValue : Fraction.MaxValue, selected) with {
                BoxSizing = new BoxSizing(width, DarkroomInterface.Fixed(2f)),
            };
            View face = new View.Flex(PhysicalAxis.Vertical, Seq(bar)
                + label.Filter(_ => !overview || chosen == Some(row.Key)).Map<View>(text => new View.Fitted(
                    new View.Text(text) { Role = chosen == Some(row.Key) ? TypeRole.Value : TypeRole.Note, MaxLines = 1 }, new View.Layers())).ToSeq()) {
                BoxSizing = new BoxSizing(width, DarkroomInterface.Fixed(StripLayout.Timeline)),
                Align = UnitPoint.Top, Gap = Gap.Inner,
            };
            return (row.Key, (Cue)new Cue.Clip(row.Span), face);
        });
        Seq<Option<NodaTime.Duration>> included = timings.Filter(static row => !row.Away).Map(static row => row.Time).Strict();
        string total = included.ForAll(static time => time.IsSome)
            ? DarkroomWords.FormatSpan(included.Choose(identity).Fold(NodaTime.Duration.Zero, static (sum, span) => sum + span), culture)
            : DarkroomWords.Write(culture, "Night.NoTime");
        return Track(frames, new Axis.Linear(domain), bars) with {
            Chosen = Some(new Bound<Selection>(frames, "", Some<Selection>(new Selection.One(chosen)), static _ => unitIO)),
            Ends = overview ? Some((
                DarkroomWords.Write(culture, "Views.Count", ("total", spans.Count), ("tonight", included.Count)), total)) : None,
        };
    }

    private static Timeline<(Key Key, Cue Cue, View Face)> Track(Key frames, Axis axis, Seq<(Key Key, Cue Cue, View Face)> items)
        => new(new PlotPlane.Track(PhysicalAxis.Horizontal, axis),
            new Bound<Seq<Lane<(Key Key, Cue Cue, View Face)>>>(frames, "",
                Some(Seq(new Lane<(Key Key, Cue Cue, View Face)>(frames, "", items) { Locked = true })), static _ => unitIO),
            static item => item.Key,
            Lens<(Key Key, Cue Cue, View Face), Cue>.New(static item => item.Cue, static cue => item => (item.Key, cue, item.Face))) {
            TrackHeight = new Metric.Points(StripLayout.Timeline),
            Guides = [],
            Face = Some<Func<(Key Key, Cue Cue, View Face), View>>(static item => item.Face),
        };

    // --- [BANDS]

    public static Seq<Row<DarkroomState>> BandWords(DarkroomState room, TestStrip strip, Snapshot<DarkroomState> state, SolvedTheme theme) {
        CultureInfo culture = state.Format.Culture;
        Seq<TestBand> bands = strip.Bands(room).Strict();
        int page = strip.PageOf(room);
        (string title, Option<string> hint, Option<Scale> limits) = strip.Source switch {
            StripSource.Looks => (DarkroomWords.Write(culture, "Strip.RenderLooks"), DarkroomWords.Write(culture, "Strip.LooksHint"), None),
            StripSource.Family family => (family.Kind.Caption, DarkroomWords.Write(culture, "Strip.FamilyHint"), None),
            StripSource.Strengths strengths => (from effect in room.Stack.Find(strengths.Effect)
                                                from main in effect.Kind.Strength
                                                let format = RhinoQuantities.Of(room.Document)
                                                let measured = main.Open(new StepScale(effect, main, bands, format))
                                                select (main.Said(effect, format),
                                                    measured.Map(step => DarkroomWords.Write(culture, "Strip.StepHint", ("step", step.Label))),
                                                    measured.Map(static step => step.Scale))).IfNone((DarkroomWords.Write(culture, "Strip.Steps"), None, None)),
        };
        return [
            Menu(title, state, Candidates(room, strip, bands, theme.Motion), hint),
            .. Pages(culture, page, strip.PageCount(room), next => DarkroomState.Write(room.Document, view =>
                view.Held<PictureTool.Strip>().Exists(active => active.Bands == strip)
                    ? view with { Tool = Some<PictureTool>(new PictureTool.Strip(strip with { Page = next })) }
                    : view)),
            .. limits.ToSeq().Bind(scale => Seq(-1, 1).Map(shift => Row.Change(DarkroomWords.Write(culture, shift < 0 ? "Strip.Finer" : "Strip.Wider"),
                (DarkroomState state) => strip.Zoom(scale, shift).Map(next => state.Tooled(Some<PictureTool>(new PictureTool.Strip(next))))))),
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Strip.Cancel"), state => DarkroomState.Write(state.Document, view =>
                view.Held<PictureTool.Strip>().Exists(active => active.Bands.Session == strip.Session)
                    ? view with { Tool = None, Preview = None }
                    : view)),
        ];
    }

    public static Seq<Row<DarkroomState>> BandWords(DarkroomState room, ViewportComparison styles, Snapshot<DarkroomState> state) {
        CultureInfo culture = state.Format.Culture;
        string title = DarkroomWords.Write(culture, "Views.StyleCompareTitle");
        return [
            styles.Stands(room) ? Menu(title, state, Candidates(room, styles))
                : DarkroomPanes.Said(title, DarkroomWords.Write(culture, "Views.StyleCompareMoved")),
            .. Pages(culture, styles.Page, styles.PageCount, page => DarkroomState.Write(room.Document, view =>
                view.ViewportComparison == Some(styles) ? view with { ViewportComparison = Some(styles with { Page = page }) } : view)),
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Strip.Cancel"), state => styles.Cancel(state.Document)),
        ];
    }

    private static Seq<Row<DarkroomState>> Pages(CultureInfo culture, int page, int pages, Func<int, IO<Unit>> visit)
        => pages <= 1 ? [] : [
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Strip.PreviousPage"), _ => visit(page - 1)) with { Shown = _ => page > 0 },
            Row.Show<DarkroomState>(nameof(Pages), _ => new View.Text(DarkroomWords.Write(culture, "Strip.Page", ("page", page + 1), ("pages", pages))) {
                Role = TypeRole.Value, Style = new(StyleRole.Caption), VerticalAlignment = Fraction.Half,
            }),
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Strip.NextPage"), _ => visit(page + 1)) with { Shown = _ => page + 1 < pages },
        ];

    private sealed record Slice(Key Id, string Label, bool Current, Fin<IO<Unit>> Pick, Func<CameraView, Option<CameraPicture>> Picture);

    private static Display<DarkroomState> Menu(string title, Snapshot<DarkroomState> state, Seq<Slice> bands, Option<string> hint = default) {
        Option<string> detail = state.Hovered.Bind(key => bands.Find(band => band.Id == key)).Map(static band => band.Label)
            || bands.Find(static band => band.Current).Map(static band => band.Label) || hint;
        return DarkroomPanes.MenuFor(new Key.Named(title), title, bands.Map<Row<DarkroomState>>((band, index) =>
            Row.Run<DarkroomState>(band.Label, _ => band.Pick) with {
                Key = band.Id,
                Emphasis = band.Current ? Emphasis.Primary : Emphasis.Standard,
                Keys = index < 9 && band.Pick.IsSucc ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + index) { Modifiers = KeyModifiers.None }) : None,
            }), state, detail);
    }

    private static Key Scope(Guid session, int page) => new Key.Ordinal((uint)page).Under(DarkroomInterface.KeyOf(session));

    private static Seq<Slice> Candidates(DarkroomState room, ViewportComparison styles) {
        Key scope = Scope(styles.Session.IfNone(styles.ViewportId), styles.Page);
        return styles.Choices.Map(choice => new Slice(DarkroomInterface.KeyOf(choice.Id).Under(scope), choice.Name, choice.Id == styles.Current.Id,
            styles.Apply(room, choice), camera => Conversions.Present(choice.Id != styles.Current.Id,
                new CameraPicture(camera, choice.Id, (camera, room.Picture.SceneStamp, styles.Appearance(choice)),
                    size => RenderPicture.Styled(room, camera, styles, choice, size)) {
                    Projection = new PictureProjection.Matched(Some(styles.ViewportId)),
                    FrameGroup = styles.Session.Map<object>(static id => id),
                }))).Strict();
    }

    private static Seq<Slice> Candidates(DarkroomState room, TestStrip strip, Seq<TestBand> bands, MotionLevel motion) {
        Key scope = Scope(strip.Session, strip.PageOf(room));
        return bands.Map(band => new Slice(band.Id.Under(scope), band.Label, band.Current,
            band.Grade.Map(_ => Pick(room.Document, motion, strip, band)), camera =>
                from stack in band.Chain
                from frame in room.Picture.Frame
                select new CameraPicture(camera, band.Id, (frame, room.Picture.Revision, stack),
                    size => RenderPicture.Slice(room, frame, stack, strip.Comparison, size)) {
                    FrameGroup = Some<object>(strip.Session),
                })).Strict();
    }

    public static Option<Widget> Banded(WidgetState<DarkroomState> room, ViewportComparison styles)
        => room.Value.Picture.LiveCamera.Filter(_ => styles.Stands(room.Value)).Bind(camera =>
            DrawBands(room, camera, Scope(styles.Session.IfNone(styles.ViewportId), styles.Page), Candidates(room.Value, styles)));

    public static Option<Widget> Banded(WidgetState<DarkroomState> room, GradedFrame frame, TestStrip strip) {
        DarkroomState state = room.Value;
        Key scope = Scope(strip.Session, strip.PageOf(state));
        return room.Theme.Bind(theme => DrawBands(room, frame.Camera, scope, Candidates(state, strip, strip.Bands(state), theme.Motion),
            strip.Filling.Map(fill => fill.Id.Under(scope))));
    }

    private static Option<Widget> DrawBands(WidgetState<DarkroomState> room, CameraView camera, Key scope, Seq<Slice> bands, Option<Key> filling = default) {
        PictureReading picture = room.Value.Picture;
        Option<Key> hover = room.Hovered.Filter(key => filling.IsNone && bands.Exists(slice => slice.Id == key && slice.Pick.IsSucc));
        Option<(CameraView Viewer, Tolerances Tolerance)> live =
            from viewer in picture.LiveCamera
            from tolerance in picture.Tolerance
            select (viewer, tolerance);
        return from theme in room.Theme.Filter(_ => !bands.IsEmpty)
               from visible in live.Match(
                   Some: sample => camera.VisibleWindow(sample.Viewer, sample.Tolerance),
                   None: static () => Some(new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing)))
               select Drawn(theme, visible);

        Widget Drawn(SolvedTheme theme, UnitRect visible) {
            Fraction focus = Fraction.Clamped(float.Max(StripLayout.BandShare, 2f / (bands.Count + 1)));
            TrackPartition target = (filling | hover)
                .Bind(id => bands.Map((band, slot) => (band.Id, Slot: slot)).Find(item => item.Id == id))
                .Map(item => TrackPartition.Focused(bands.Count, item.Slot, filling.IsSome ? Fraction.MaxValue : focus))
                .IfNone(() => TrackPartition.Equal(bands.Count));
            TrackPartition layout = room.Sampled(scope, target, filling.IsSome ? s_fillMotion : s_bandMotion);
            Option<(float Origin, float Width, float Scale)> frame =
                from sample in live
                from window in sample.Viewer.VisibleWindow(camera, sample.Tolerance)
                from session in room.Session
                let stage = session.Stage
                let pixels = stage.Scale * stage.Regions.Head.Map(static region => region.Frame.Width).IfNone(stage.Bounds.Width)
                let viewport = picture.LiveRegion.Map(static region => (region.Left, region.Width)).IfNone((0f, 1f))
                let width = pixels * viewport.Width * ((float)window.High.X - (float)window.Low.X)
                where width is > 0f and < float.PositiveInfinity
                select (pixels * float.FusedMultiplyAdd((float)window.Low.X, viewport.Width, viewport.Left), width, stage.Scale);
            Seq<(float Start, float End)> edges = frame.Map(bounds => layout.PixelSpans(bounds.Origin, bounds.Width)).IfNone(layout.Spans);
            Seq<(Slice Band, float Left, float Right)> spans = bands.Zip(edges, static (band, span) => (band, span.Start, span.End)).Strict();
            Widget images = Monoid.combine(spans.Filter(span => span.Right > span.Left || filling.IsSome)
                .Map(span => Band(camera, span.Band,
                    new UnitRect(new UnitPoint(At(span.Left), visible.Low.Y), new UnitPoint(At(span.Right), visible.High.Y)), filling.IsSome)));
            return filling.IsSome ? images
                : images + Ruler(room, Area(camera.Sheet, visible), theme, spans, hover, frame.Map(static region => region.Width / region.Scale).IfNone(float.PositiveInfinity));

            Fraction At(float offset) => visible.Low.X.Toward(visible.High.X, offset).IfNone(visible.Low.X);
        }
    }

    private static Rectangle3d Area(Rectangle3d sheet, UnitRect crop)
        => new(sheet.Plane, new Rhino.Geometry.Interval(sheet.X.ParameterAt((float)crop.Low.X), sheet.X.ParameterAt((float)crop.High.X)),
            new Rhino.Geometry.Interval(sheet.Y.ParameterAt((float)crop.High.Y.Complement), sheet.Y.ParameterAt((float)crop.Low.Y.Complement)));

    private static Widget Band(CameraView camera, Slice slice, UnitRect crop, bool filling) {
        Rectangle3d area = Area(camera.Sheet, crop);
        string failed = DarkroomWords.Write(LocalText.Culture, "Strip.Unavailable");
        return slice.Pick.Match<Widget>(
            Succ: select => {
                StateEdit click = new((_, _) => select);
                return slice.Picture(camera).Match<Widget>(
                    Some: picture => new WidgetPart(picture with {
                        Clip = Some(crop),
                        Unavailable = Some((DarkroomWords.Write(LocalText.Culture, "Strip.Loading"), failed)),
                    }) { Input = filling ? new PartInput.Passive() : new PartInput.Press(click) { Key = slice.Id } },
                    None: () => filling ? Widget.Empty : DarkroomModel.Surface(area, click, slice.Id));
            },
            Fail: error => crop.Low.X == crop.High.X ? Widget.Empty : new WidgetPart(
                new Primitive.Path(toSeq(area.ToPolyline()).Take(4).Map(static corner => (ScalarPoint)corner)) { Closed = true },
                new Primitive.Label(failed, area.Center)) {
                Input = new PartInput.Passive(), Tooltip = error.Message,
                Role = WidgetRole.Content, Style = new WidgetStyle { Fill = Some<WidgetPaint>(DarkroomPanes.Black.Color), OccludedOpacity = 1d },
            });
    }

    private static Widget Ruler(WidgetState<DarkroomState> room, Rectangle3d area, SolvedTheme theme,
        Seq<(Slice Band, float Left, float Right)> spans, Option<Key> hover, double width) {
        Rhino.Geometry.Plane plane = area.Plane with { Origin = area.PointAt(0d, 0d) };
        WidgetPart anchor = WidgetPart.Anchored(area.Center);
        Scalar point = new Scalar.PointAt(anchor);
        double gap = theme.Points(Gap.Cell);
        Scalar tick = (gap * point).Min(area.Width / 4d);
        Scalar baseline = ((2d * theme.Control + 2d * theme.Points(Gap.Float)) * point).Min(area.Height / 3d);
        Scalar fade = (3d * baseline).Min(area.Height);
        ColorBinding.Set black = new(DarkroomPanes.Black.Color);
        WidgetPart shade = new(new Primitive.Path(At(0d, 0d), At(area.Width, 0d), At(area.Width, fade), At(0d, fade)) {
            Closed = true,
            Fill = new Gradient(At(0d, fade), At(0d, 0d), GradientType.Linear, [
                new GradientStop(0d, black.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0d))),
                new GradientStop(0.45d, black.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0.56d))),
                new GradientStop(1d, black.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0.74d))),
            ]),
        }) {
            Role = WidgetRole.Content, Style = new WidgetStyle { Fill = Some<WidgetPaint>(black) },
        };
        WidgetPaint ink = DarkroomPanes.White.Color;
        WidgetStyle mark = new() {
            Stroke = Some(ink), OccludedOpacity = 1d, HaloWidth = 0d, Opacity = Some<Scalar>(0.72d),
        };
        WidgetPart rule = new(new Primitive.Path(At(0d, baseline), At(area.Width, baseline))) {
            Role = WidgetRole.Trace, Style = mark,
        };
        Seq<(double At, bool Lit)> seams = spans.Zip(spans.Tail, (first, next) =>
            (At: area.Width * first.Right, Lit: hover == Some(first.Band.Id) || hover == Some(next.Band.Id))).Strict();
        WidgetPart ticks = new([Slash(tick), .. seams.Map(seam => Slash(seam.At)), Slash(area.Width - tick)]) {
            Role = WidgetRole.Tick, Style = mark,
        };
        WidgetPaint selected = s_selected;
        return new Widget([anchor, shade, rule, ticks,
            .. seams.Map(seam => new WidgetPart(new Primitive.Path(At(seam.At, area.Height), At(seam.At, baseline))) {
                Role = WidgetRole.Trace, Style = mark with { Opacity = Some<Scalar>(seam.Lit ? 0.95d : 0.4d) },
            }),
            .. spans.Map(Label),
        ]);

        ScalarPoint At(Scalar x, Scalar y) => ScalarPoint.On(plane, x, y);

        Primitive.Path Slash(Scalar x) => new(At((x - tick).Max(0d), baseline - tick), At((x + tick).Min(area.Width), baseline + tick));

        WidgetPart Label((Slice Band, float Left, float Right) span) {
            (Slice band, float left, float right) = span;
            bool emphasized = hover.IsSome ? hover == Some(band.Id) : band.Current;
            double size = theme.Typed(emphasized ? TypeRole.Heading : TypeRole.Body).Size;
            WidgetStyle lettering = new() {
                FontSize = Some<Scalar>(size), Weight = emphasized ? Rhino.DocObjects.Font.FontWeight.Medium : Rhino.DocObjects.Font.FontWeight.Normal,
                Ink = Some(emphasized ? selected : ink),
            };
            double advance = room.Width(band.Label, size, lettering);
            bool upright = advance + 2d * gap > width * (right - left);
            (double across, double up) = upright ? (size, advance) : (advance, size);
            return new WidgetPart(new Primitive.Label(band.Label, At(area.Width * (left + right) / 2d, baseline + (2d * gap + up / 2d) * point)) {
                Along = Some(upright ? plane.YAxis : plane.XAxis),
            }) {
                Role = WidgetRole.Content, Style = lettering,
                Shown = Some((area.Width * (right - left) > (across + 2d * gap) * point)
                    * (area.Height > baseline + (up + 4d * gap) * point)),
            };
        }
    }

    private static IO<Unit> Pick(RhinoDoc doc, MotionLevel motion, TestStrip strip, TestBand band) {
        return IO.lift(DarkroomPlugIn.Clock.GetTimestamp).Bind(Fill).OnMainThread;

        IO<Unit> Fill(long start) {
            bool Active(DarkroomView view) => view.Held<PictureTool.Strip>().Exists(tool =>
                tool.Bands.Session == strip.Session && tool.Bands.Filling == Some((band.Id, start)));
            IO<Fraction> tick = MainLoop.Turn.Bind(_ => IO.lift(() => Fraction.Clamped((float)(DarkroomPlugIn.Clock.GetElapsedTime(start) / s_fillTime))));
            return (from opened in DarkroomState.Write(doc, view => view.Held<PictureTool.Strip>().Exists(tool => tool.Bands == strip)
                        ? view with { Tool = Some<PictureTool>(new PictureTool.Strip(strip with { Filling = Some((band.Id, start)) })) }
                        : view)
                    from waited in when(motion == MotionLevel.Full,
                        MainLoop.Continuous(repeatUntil(tick, static progress => progress == Fraction.MaxValue).Map(static _ => unit))).As()
                    from current in DarkroomState.Of(doc).Read
                    from picked in current.Head.Filter(state => Active(state.View)).Bind(state => strip.Bands(state)
                        .Find(choice => choice.Id == band.Id && choice.Grade == band.Grade)
                        .Map(choice => IO.lift(choice.Pick(state)).Bind(static run => run))).IfNone(unitIO)
                    select picked).Ensuring(DarkroomState.Write(doc, view => Active(view) ? view with { Tool = None } : view));
        }
    }

    private sealed record StepScale(Effect Effect, Property<Effect> Main, Seq<TestBand> Bands, QuantityFormat Format) : IShapeReader<Option<(Scale Scale, string Label)>> {
        public Option<(Scale Scale, string Label)> Read<T>() where T : notnull
            => Main is Property<Effect, T> property && property.Domain(Effect) is Domain<T>.Measured measured
                ? Some((measured.Scale, Format.Write(measured.Scale.Notation,
                    Bands.Choose(band => band.Chain.Bind(chain => chain.Find(Effect.Id)).Bind(property.Read).Bind(static value => Domain.Number(value)))
                        .Strict() is var values
                        ? values.Zip(values.Tail, static (first, next) => double.Abs(next - first)).Find(static step => step > 0d).IfNone(measured.Scale.Step)
                        : measured.Scale.Step)))
                : None;
    }
}
