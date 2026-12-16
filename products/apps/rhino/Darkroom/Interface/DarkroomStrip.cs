using System.Globalization;
using System.Numerics;
using Darkroom.Looks;
using Darkroom.Queue;
using NodaTime;
using NodaTime.Text;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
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
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DarkroomStrip {

    // --- [MEMBERS]

    private static readonly Key s_stop = Key.Slot.Handle;
    private static readonly Notation s_stopLabels = new Notation.Number(0) { Signed = true };
    private static readonly StyleRole s_lightTrace = new(StyleRole.Series);
    private static readonly StyleRole s_grayLine = new(StyleRole.Series);
    private static readonly StyleRole s_burntShare = new();
    private static readonly StyleSheet s_levels = new([
        (s_lightTrace, new ViewStyle { Strokes = Seq(new Stroke(new ColorValue.Hue(PaletteHue.Mark))) }),
        (s_grayLine, new ViewStyle { Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong) { Alpha = Fraction.Create(0.75f) })) }),
        (s_burntShare, new ViewStyle {
            Fills = Seq<Material>(new Material.Hatch(new ColorValue.Ink(Ink.Soft), 45f, 4f, 1f)),
        }),
    ]);
    private static readonly TimeSpan s_fillTime = TimeSpan.FromMilliseconds(300);

    private static readonly StyleRole s_margin = new();
    private static readonly StyleRole s_surface = new();
    private static readonly StyleRole s_end = new();
    private static readonly ColorValue s_black = new ColorValue.Fixed(new Unicolour("#000000"));
    private static readonly ViewStyle s_lit = ViewStyle.Unpainted with { Opacity = Fraction.MaxValue, Text = new ColorValue.Ink(Ink.Strong) };
    private static readonly StyleSheet s_film = new([
            (s_margin, ViewStyle.Unpainted with { Lengths = [(StyleLength.Inset, Gap.Inset)] }),
            (s_surface, DarkroomPanes.Frost with {
                Lengths = [(StyleLength.Radius, new Metric.Points(7f)), (StyleLength.Inset, new Metric.Points(6f)), (StyleLength.Gap, new Metric.Points(6f))],
                Transition = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(420), Easing.Validated(0.32d, 0.72d, 0.2d, 1d).ThrowIfFail()),
            }),
            (s_end, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(2f))] }),
            (StyleRole.Button, ViewStyle.Unpainted with {
                Lengths = [(StyleLength.Inset, new Metric.Points(0f)), (StyleLength.Extent, new Metric.Points(16f))],
                Opacity = Fraction.Create(0.77f),
                States = [(StyleState.Chosen, s_lit), (StyleState.Primary, s_lit), (StyleState.Hovered, s_lit)],
            }),
            (StyleRole.Card, ViewStyle.Unpainted with {
                Clips = true,
                Lengths = [(StyleLength.Radius, new Metric.Points(2f))],
                States = [
                    (StyleState.Chosen, ViewStyle.Unpainted),
                    (StyleState.Muted, new ViewStyle { Opacity = Fraction.Create(0.28f) }),
                    (StyleState.Refused, new ViewStyle {
                        Strokes = Seq(new Stroke(new ColorValue.Fixed(new Unicolour("#FF6242")))),
                        Lengths = [(StyleLength.Stroke, new Metric.Points(1.5f))],
                    }),
                ],
            }),
            (StyleRole.OverlayCaption, new ViewStyle {
                Text = new ColorValue.Fixed(new Unicolour("#FFFFFF")),
                Lengths = [(StyleLength.Inset, new Metric.Points(5f))],
                Fills = Seq<Material>(new Material.Gradient(new ColorRamp.Smooth([
                    new Stop(s_black with { Alpha = Fraction.MinValue }, Fraction.Create(0.4f)),
                    new Stop(s_black with { Alpha = Fraction.Create(0.62f) }, Fraction.MaxValue),
                ]), new GradientShape.Linear(90f))),
            }),
    ]);

    public static Pane<DarkroomState> Pane { get; } = new("Strip", new Place.Floating(UnitPoint.Bottom) { Region = Region.Active },
        new Group<DarkroomState> {
            Content = static (snapshot, session, _, _) => snapshot.Targets.Head.Bind(room => room.Strip(session)
                .Map(content => Seq<Row<DarkroomState>>(Row.Show<DarkroomState>(Label(content), _ => Film(room, content, snapshot, session))))).IfNone([]),
        }) {
        Tier = Tier.Strip,
        Shown = static (room, session) => room.Strip(session).IsSome,
    };

    // --- [FRAMES]

    private static View Film(DarkroomState room, StripContent content, Snapshot<DarkroomState> snapshot, SessionView session) {
        SKRect viewport = session.Stage.Regions.Head.Map(static region => region.Frame).IfNone(session.Stage.Bounds);
        bool compact = viewport.Width < 600f || viewport.Height < 420f;
        float height = compact ? 42f : 54f;
        float rest = compact ? 36f : 48f;
        float wide = compact ? 104f : 144f;
        float available = viewport.Width - 2f * (compact ? 10f : 70f) - 12f;
        Strip<DarkroomState> controls = new([], snapshot);
        Option<Key> hover = snapshot.Hovered;

        View End(params Seq<Command<DarkroomState>> actions)
            => new View.Flex(PhysicalAxis.Vertical, actions.Map(action => controls.Button(action with {
                Help = action.Name,
                Name = action.Icon.IsSome ? None : action.Name,
            }) with {
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(28f), DarkroomInterface.Fixed((height - 2f) / 2f)),
            })) { Style = new(s_end), BoxSizing = new BoxSizing(Sizing.Content, DarkroomInterface.Fixed(height)) };

        View RowOf<T>(CollectionView<T> collection, Seq<Command<DarkroomState>> left, Seq<Command<DarkroomState>> right) where T : notnull {
            int count = collection.Items.Value.Map(static items => items.Count).IfNone(0);
            float gap = count > 30 ? 1f : 3f;
            float chosen = collection.Chosen.Bind(static choice => choice.Value).Bind(static selection => selection.Lead).IsSome
                ? wide : rest;
            float width = left.IsEmpty ? available : float.Min(available - 68f, chosen + int.Max(0, count - 1) * (rest + gap));
            View row = collection with {
                Arrangement = new Arrangement.Frames {
                    Height = DarkroomInterface.Fixed(height),
                    Rest = DarkroomInterface.Fixed(rest) with { Limits = new Limits(new Metric.Points(1f), None) },
                    Chosen = new Metric.Points(wide),
                    Hovered = new Metric.Points(compact ? 34f : 40f),
                    Magnified = new Metric.Points(63f),
                    Neighbours = [new Metric.Points(35f), new Metric.Points(20f)],
                    Spacing = new Metric.Points(gap),
                    CaptionMin = new Metric.Points(44f),
                },
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(float.Max(1f, width)), Sizing.Content),
            };
            return new View.Flex(PhysicalAxis.Horizontal, left.IsEmpty ? Seq(row) : Seq(End(left), row, End(right))) { Style = new(s_surface) { Rules = s_film } };
        }

        Option<StripSource.Strengths> steps = room.LastOpen.Bind(effect => effect.Kind.Strength.Map(main => new StripSource.Strengths(effect.Id, main.Key)));
        StripContent pictures = steps.Map<StripContent>(static step => new StripContent.Strengths(step.Effect)).IfNone(static () => new StripContent.Looks());
        Command<DarkroomState> Switch(StripContent mode, string icon)
            => Row.Change<DarkroomState>(Label(mode), held => {
                DarkroomState closed = held.Walled ? held.ShutWall : held;
                return closed with { View = closed.View with { Strip = mode == content ? pictures : mode, Preview = None } };
            }) with { Icon = DarkroomPanes.IconFor(icon), Emphasis = mode == content ? Emphasis.Primary : Emphasis.Standard };
        Seq<Command<DarkroomState>> modes = [Switch(pictures, pictures is StripContent.Strengths ? "Steps" : "Looks"), Switch(new StripContent.Views(), "Views")];
        Command<DarkroomState> add = ViewRows.AddView with { Icon = DarkroomPanes.IconFor("Add") };
        View film = content switch {
            StripContent.Levels => new View.Flex(PhysicalAxis.Horizontal, LevelsBar(room, float.Clamp(viewport.Width - 126f, 110f, 560f)).Map(controls.Button)) {
                Style = new(s_surface) { Rules = s_film }, Align = UnitPoint.Center,
            },
            StripContent.Night => RowOf(Views(room, ViewRows.NightEntries, snapshot, available / height), [], []),
            StripContent.Views => session.Tool == DarkroomInterface.Views
                ? RowOf(Views(room, ViewRows.Entries, snapshot), [Every], [add])
                : RowOf(Views(room, ViewRows.Entries, snapshot), modes, [Every, add]),
            StripContent.Strengths => steps.Bind(source => Some(new TestStrip(source).Bands(room).Strict()).Filter(static bands => !bands.IsEmpty)
                .Map(bands => RowOf(Strengths(room, source, bands, hover), modes, [Lay(source), Every])))
                .IfNone(() => RowOf(Looks(room, hover), modes, [Lay(new StripSource.Looks()), Every])),
            StripContent.Looks => RowOf(Looks(room, hover), modes, [Lay(new StripSource.Looks()), Every]),
        };
        return compact ? film : new View.Layers(film) { Style = new(s_margin) { Rules = s_film } };
    }

    private static string Label(StripContent content)
        => DarkroomWords.Write(LocalText.Culture, content switch {
            StripContent.Looks => "Strip.Looks",
            StripContent.Strengths => "Strip.Steps",
            StripContent.Views => "Strip.Views",
            StripContent.Levels => "Strip.Levels",
            StripContent.Night => "Strip.Night",
        });

    private static Command<DarkroomState> Lay(StripSource source)
        => Row.Change(DarkroomWords.Write(LocalText.Culture, "Strip.Lay"),
            (DarkroomState room) => (room.Walled ? room.ShutWall : room).Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(source))))) with {
            Icon = DarkroomPanes.IconFor("Strip"),
        };

    private static Command<DarkroomState> Every { get; } = Row.Change(DarkroomWords.Write(LocalText.Culture, "Strip.Every"), static (DarkroomState room) =>
        room.Walled ? room.ShutWall : room with { View = room.View with { Wall = new WallState.Every(room.View.Wall.Seen) } }) with {
        Icon = DarkroomPanes.IconFor("Wall"),
    };

    // --- [LOOKS]

    private static CollectionView<Looks.Look.Stack> Looks(DarkroomState room, Option<Key> hover) {
        CultureInfo culture = LocalText.Culture;
        Option<Guid> active = SelectedLook(room);
        Option<Guid> edited = room.Walled ? None : active;
        return Frames(
            new Key.Named(nameof(StripContent.Looks)), room.Looks.Stacks, static look => DarkroomInterface.KeyOf(look.Id), active.Map(DarkroomInterface.KeyOf), hover,
            look => new Item<Looks.Look.Stack>(look.Name) {
                Picture = Some<ItemPicture>(new ItemPicture.Live((room.Picture.Frame, room.Picture.Revision, room.Stack, look, edited), size => RenderPicture.Frame(
                    PictureCache.Of(room.Document), room, edited == Some(look.Id) ? room.Stack : look.On(room.Stack), None, Sized(size, room.Looks.Stacks.Count)))),
                Actions = [
                    Row.Run<Looks.Look.Stack>(DarkroomWords.Write(culture, "Strip.Apply"), held => Applied(room, held)),
                    Row.Run<Looks.Look.Stack>(DarkroomWords.Write(culture, "Strip.Compare"), _ => DarkroomState.Write(room.Document, view =>
                        (room with { View = view }).ShutWall.Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Looks())))).View)),
                    Row.Run<Looks.Look.Stack>(DarkroomWords.Write(culture, "Strip.All"), held => Applied(room, held) >> DarkroomState.Write(room.Document, view =>
                        view with { Preview = None, Wall = new WallState.Every(view.Wall.Seen) })),
                    Row.Run<Looks.Look.Stack>(DarkroomWords.Write(culture, "Strip.Copy"), held => Applied(room, held) >> DarkroomState.Write(room.Document, view =>
                        view with { Preview = None, Naming = Some(new LookDraft(DarkroomWords.Write(culture, "Look.Copy", ("look", held.Name)), LookPlace.Document)) })),
                    .. Writable(look),
                ],
            },
            look => when(active != Some(look.Id), Applied(room, look)).As().Ensuring(Preview(room, None)),
            look => Preview(room, look.Filter(held => active != Some(held.Id)).Map<PicturePreview>(static held => new PicturePreview.Look(held.Id))),
            Some<Func<Looks.Look.Stack, Edit<string>, IO<Unit>>>((look, edit) => when(edit.Phase == EditPhase.Commit,
                IO.lift(edit.From(Some(look.Name))).Bind(name => EditLook(room, new LookEdit.Renamed(look.Id, name)))).As()));

        Seq<Command<Looks.Look.Stack>> Writable(Looks.Look.Stack look)
            => look.Place.Writable ? [
                    Row.Run<Looks.Look.Stack>(DarkroomWords.Write(culture, "Look.Rename"), held => DarkroomPanel.Asked(room.Document,
                            new Question<string>(DarkroomWords.Write(culture, "Look.Rename"), held.Name) { Accept = DarkroomWords.Write(culture, "Look.Rename") })
                        .Bind(answer => answer.Map(name => EditLook(room, new LookEdit.Renamed(held.Id, name))).IfNone(unitIO))),
                    Row.Run<Looks.Look.Stack>(DarkroomWords.Write(culture, "Look.MoveTo"), held => DarkroomPanel.Asked(room.Document,
                        new Question<LookPlace>(DarkroomWords.Write(culture, "Look.MoveTo"), held.Place,
                        new Group<LookPlace>(Row.Choose<LookPlace, LookPlace>(DarkroomWords.Write(culture,
                            "Command.Place"), _ => room.Looks.SavePlaces, static (_, place) => place) with {
                            Face = static (_, place) => new Item<LookPlace>(DarkroomWords.Place(place, LocalText.Culture)),
                        })))
                        .Bind(answer => answer.Map(place => EditLook(room, new LookEdit.Moved(held.Id, place))).IfNone(unitIO))),
                    Row.Run<Looks.Look.Stack>(DarkroomWords.Write(culture, "Look.Delete"), held => EditLook(room,
                        new LookEdit.Deleted(held.Id))) with { Emphasis = Emphasis.Destructive },
        ] : [];
    }

    private static IO<Unit> Applied(DarkroomState room, Looks.Look.Stack look) {
        CultureInfo culture = LocalText.Culture;
        return room.View.Wall is WallState.Every { Target.IsSome: true } wall
            ? RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(
                DarkroomWords.Write(culture, "Undo.View.Look",
                    ("view", room.Queue.Entries.Find(entry => wall.Target == Some(entry.Id)).Map(static entry => entry.Label).IfNone(room.Now.Label)),
                    ("look", look.Name)),
                queue => queue.Entries.Find(entry => wall.Target == Some(entry.Id))
                    .ToFin(Fault.Of(DarkroomReason.Missing, wall.Target))
                    .Map(entry => queue.Replaced(entry with { Look = Some(look.Id) }))))
            : LookLibrary.Apply(room.Document, look, DarkroomWords.AppliedLook(look.Name, culture));
    }

    private static Option<Guid> SelectedLook(DarkroomState room)
        => room.View.Wall is WallState.Every { Target.IsSome: true } wall
            ? wall.Target.Bind(id => room.Queue.Entries.Find(entry => entry.Id == id)).Bind(static entry => entry.Look)
            : room.BaseLook.Map(static look => look.Id);

    private static IO<Unit> EditLook(DarkroomState room, LookEdit edit) => LookLibrary.Edit(room.Document, edit, DarkroomWords.Undo(edit, room.Looks, LocalText.Culture));

    private static CollectionView<QueuedRender> Views(DarkroomState room, Items<DarkroomState, QueuedRender> views,
        Snapshot<DarkroomState> snapshot, float aspect = 0f) {
        Seq<QueuedRender> entries = views.Member.Read(room).IfNone([]).Filter(entry => views.Holds(room, entry)).Strict();
        Option<Guid> active = views.Weight.IsSome ? room.Run.Rendering : room.View.Entry;
        HashMap<Guid, float> spans = views.Weight.Map(measure => toHashMap(entries.Map(entry => (entry.Id, measure(room, entry))))).IfNone([]);
        float total = Enumerable.Sum(spans.Values);
        Item<QueuedRender> Face(QueuedRender entry) {
            Item<QueuedRender> item = views.Face(room, entry);
            Item<QueuedRender> face = item with {
                Progress = item.Progress.Filter(static progress => progress is Progress.Failed),
                Omitted = !entry.Active || room.View.LeftOut.Contains(entry.Id),
            };
            int cells = spans.Find(entry.Id).Filter(_ => total > 0f && entry.Frames > 1)
                .Map(width => int.Min(entry.Frames, int.CreateSaturating(float.Ceiling(aspect * width / total)))).IfNone(1);
            if (cells <= 1) return face;

            Seq<View> sequence = toSeq(Range(0, cells)).Map(index => {
                int moment = int.CreateChecked((long)index * (entry.Frames - 1) / (cells - 1));
                DarkroomView view = room.View with { Entry = Some(entry.Id), Moment = moment };
                return new LivePicture(ViewRows.Picture(room with { View = view }, entry)).Grown();
            });
            return face with {
                Picture = Some<ItemPicture>(new ItemPicture.Drawn(new View.Flex(PhysicalAxis.Horizontal, sequence) { Gap = Gap.Row })),
            };
        }

        Option<Darkroom.Queue.Series> finished = room.Chosen.Filter(entry => room.Run.TakeOf(entry.Id)
            .Map(take => take.Frames.Count >= entry.Frames).IfNone(() => room.Run.Kept.Exists(id => id == entry.Id)))
            .Bind(static entry => entry.Series).Filter(static series => series.Count > 1);
        Key frames = views.Member.Key;
        return Frames(frames, entries, static entry => DarkroomInterface.KeyOf(entry.Id), active.Map(DarkroomInterface.KeyOf), snapshot.Hovered,
            Face,
            entry => ViewRows.Stand(room, entry), static _ => unitIO,
            views.Renamed.Map<Func<QueuedRender, Edit<string>, IO<Unit>>>(rename => (entry, edit) => rename(room, entry, edit))) with {
            Weight = views.Weight.Map<Func<QueuedRender, float>>(_ => entry => spans[entry.Id]),
            Track = Some<Func<Seq<(QueuedRender Item, float Start, float End)>, View>>(layout =>
                views.Weight.IsSome ? NightTrack(room, layout, snapshot.Format.Culture)
                    : finished.Map(series => SunTrack(series, Property.Of(static (DarkroomState state) => state.View.Moment).In(snapshot),
                        frames, snapshot.Format.Culture, layout[^1].End))
                        .IfNone(() => DurationTrack(room, layout, frames, snapshot.Format.Culture, snapshot.Hovered))),
        };
    }

    // --- [STRENGTHS]

    private static CollectionView<TestBand> Strengths(DarkroomState room, StripSource.Strengths source, Seq<TestBand> bands, Option<Key> hover) {
        Option<UnitRect> crop = room.Picture.Reaches.Find(source.Effect).Filter(static reach => reach.Peak > 0f).Map(static reach => Crop(reach.Place, 0.62f));
        Option<string> name = room.Stack.Find(source.Effect).Map(static effect => effect.Kind.Name);
        return Frames(new Key.Named(nameof(StripContent.Strengths)), bands, static band => new Key.Ordinal((uint)band.Index),
            bands.Find(static band => band.Current).Map(static band => (Key)new Key.Ordinal((uint)band.Index)), hover,
            band => new Item<TestBand>(name.Filter(_ => band.Current).Map(effect =>
                DarkroomWords.Write(LocalText.Culture, "Strip.Current", ("effect", effect), ("value", band.Label))).IfNone(band.Label)) {
                Actions = [
                    Row.Run<TestBand>(DarkroomWords.Write(LocalText.Culture, "Strip.Use", ("value", band.Label)), held => held.Pick(room)),
                    Row.Run<TestBand>(DarkroomWords.Write(LocalText.Culture, "Strip.CompareSteps"), _ => DarkroomState.Write(room.Document, view =>
                        view with { Preview = None, Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(source))) })),
                ],
                Picture = band.Chain.Map<ItemPicture>(stack => new ItemPicture.Live((room.Picture.Frame, room.Picture.Revision, stack, band.Current, crop),
                    size => RenderPicture.Frame(PictureCache.Of(room.Document), room, stack,
                        band.Current ? None : crop, Sized(size, bands.Count)))),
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

    private static SKSizeI Sized(SKSizeI size, int count) => count > 20 || size.Height <= 42 ? new(168, 114) : new(336, 228);

    private static UnitRect Crop(UnitPoint at, float span) {
        Vector2 from = Vector2.Clamp(at.Vector - new Vector2(span / 2f), Vector2.Zero, new Vector2(1f - span));
        return new(new UnitPoint(Fraction.Clamped(from.X), Fraction.Clamped(from.Y)),
            new UnitPoint(Fraction.Clamped(from.X + span), Fraction.Clamped(from.Y + span)));
    }

    // --- [LEVELS]

    private static (string Title, AxisRange Domain) Measure(ScopeKind scope)
        => scope.Map(
            histogram: ("Levels.Histogram", ScopeKind.Stops),
            waveform: ("Levels.Waveform", AxisRange.Validated(0f, 100f).ThrowIfFail()),
            vectorscope: ("Levels.Vectorscope", AxisRange.Validated(-0.5f, 0.5f).ThrowIfFail()),
            chromaticity: ("Levels.Chromaticity", AxisRange.Unit));

    private static Seq<Row<DarkroomState>> LevelsBar(DarkroomState room, float width)
        => [Row.Choose<DarkroomState, ScopeKind>(DarkroomWords.Write(LocalText.Culture, "Strip.Scope"), static _ => toSeq(ScopeKind.Items),
                static (state, scope) => state with { View = state.View with { Scope = scope } }) with {
                Icon = DarkroomPanes.IconFor("Levels"),
                Name = None,
                Help = DarkroomWords.Write(LocalText.Culture, Measure(room.View.Scope).Title),
                Face = static (_, scope) => new Item<ScopeKind>(DarkroomWords.Write(LocalText.Culture, Measure(scope).Title)),
            },
            .. room.Picture.Levels.Map(levels => (Row<DarkroomState>)new Field<DarkroomState, float>(LightPoint.Light) {
                Name = None,
                Arrangement = new Arrangement.Frames(),
                Control = new FieldForm<float>.Drawn(exposure => Levels(room.View.Scope, levels, exposure, width)),
            }).ToSeq(),
            Row.Change(DarkroomWords.Write(LocalText.Culture, "Pill.Done"), static (DarkroomState state) => state.Tooled(None))];

    private static View.Flex Levels(ScopeKind scope, LevelsReading levels, Bound<float> exposure, float width) {
        CultureInfo culture = exposure.Format.Culture;
        string burnt = DarkroomWords.Write(culture, "Levels.Burnt", ("percent", double.Round(100d * (float)levels.Burnt, 1, MidpointRounding.AwayFromZero)));
        View chart = scope == ScopeKind.Histogram
            ? Histogram(levels, exposure, static (range, samples) => new Figure.Curve(range, samples) { Fill = Some<Floor>(new Floor.Baseline(0f)) })
            : levels.ScopePlot.Map<View>(plot => {
                (string title, AxisRange domain) = Measure(scope);
                PlotPlane.Cartesian plane = new(new Axis.Linear(domain), PlotPlane.Cartesian.Unit.Y);
                return new View.Plotted(plane, new Pinned(plane.Center, new View.Mark(plot) { Style = new(s_grayLine) }),
                    new Pinned(plane.Center, new View.Mark(new Figure.Grid(PhysicalAxis.Horizontal)) { Style = new(StyleRole.Grid) }),
                    new Pinned(plane.Center, new View.Mark(new Figure.Grid(PhysicalAxis.Vertical)) { Style = new(StyleRole.Grid) })) {
                    Guides = [new Rasm.UI.Plotting.Guide(PhysicalAxis.Horizontal) { Title = DarkroomWords.Write(culture, title) }],
                };
            }).IfNone(static () => new View.Layers());
        PlotPlane.Cartesian share = PlotPlane.Cartesian.Unit;
        Seq<View> coverage = Figure.Region.Spanning(1f - (float)levels.Burnt, 1f, 0f, 1f).Map<View>(region =>
            new View.Plotted(share, new Pinned(share.Center, new View.Mark(region) { Style = new(s_burntShare) })) {
                BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(2f)),
            }).ToSeq();
        return new View.Flex(PhysicalAxis.Vertical,
            Seq(chart with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(48f)) })
            + coverage + Seq<View>(new View.Flex(PhysicalAxis.Horizontal, new View.Text(burnt) { Role = TypeRole.Note }) { Align = UnitPoint.Trailing })) {
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(width)), Sizing.Content),
            Style = new(None) { Rules = s_levels },
        };
    }

    internal static Chart Histogram(LevelsReading levels, Bound<float> exposure, Func<AxisRange, Samples, Figure> picture, Option<float> probe = default) {
        CultureInfo culture = exposure.Format.Culture;
        Samples drawn = levels.PictureHistogram;
        Samples plain = levels.PlainHistogram;
        float peak = drawn.Reach.Joined(plain.Reach).Range.Map(static reached => reached.High).Filter(static high => high > 0f).IfNone(1f);
        AxisRange heights = AxisRange.Validated(0f, peak).ThrowIfFail();
        float center = heights.Mid;
        Bound<double> stops = exposure.Focused(static value => Some((double)value), static (_, value) => (float)value);
        Chart chart = new([
            new(DarkroomWords.Write(culture, "Strip.Picture"), picture(ScopeKind.Stops, drawn)) {
                Color = new ColorValue.Ink(Ink.Strong) { Alpha = Fraction.Create(0.34f) },
            },
            new(DarkroomWords.Write(culture, "Strip.Light"), new Figure.Curve(ScopeKind.Stops, plain)) { Role = s_lightTrace },
            new(DarkroomWords.Write(culture, "Strip.MiddleGray"),
                new Figure.Path([new Vector2(0f, heights.From), new Vector2(0f, heights.To)])) { Role = s_grayLine },
        ]) {
            Plane = new PlotPlane.Cartesian(new Axis.Linear(ScopeKind.Stops) { Notation = s_stopLabels }, new Axis.Linear(heights) { Exponent = Factor.Clamped(0.5f) }),
            Guides = Some(Seq(new Rasm.UI.Plotting.Guide(PhysicalAxis.Horizontal) {
                Format = Some<Func<float, string>>(at => at is 0f ? DarkroomWords.Write(culture, "Strip.MiddleGrayAxis") : exposure.Format.Write(s_stopLabels, at)),
            })),
            Style = new(None) { Rules = s_levels },
            ShowLegend = false,
            Interaction = new Part.Drag<double>(stops, new Grips<double>(
                value => [new Grip(s_stop, new Vector2((float)value, center))],
                (value, moved, _) => (moved.Head.Map(static grip => (double)grip.At.X).IfNone(value), [])) {
                Placed = static (value, _, _) => Some((value, s_stop)),
            }) {
                Ground = CursorShape.Resizing(PhysicalAxis.Horizontal),
                Face = static (_, _) => new View.Layers(),
            },
        };
        return probe.Map(at => chart with {
            Series = chart.Series.Add(new(new Key.Named(nameof(DarkroomView.Probe)), exposure.Format.Write(s_stopLabels, at),
                new Figure.Path([new Vector2(at, heights.From), new Vector2(at, heights.To)])) { Role = s_lightTrace }),
        }).IfNone(chart);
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
                    BoxSizing = new BoxSizing(DarkroomInterface.Fixed(8f), DarkroomInterface.Fixed(8f)),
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
            new View.Plotted(plane, bars) { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(8f)) },
            new View.Plotted(plane, [
                .. start.Map(first => Label(first, 0f, UnitPoint.Leading)).ToSeq(),
                .. hours,
                .. finish.Map(last => Label(last, 1f, UnitPoint.Trailing)).ToSeq(),
            ]) { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(22f)) }) { Gap = Gap.Row };
    }

    private static View SunTrack(Darkroom.Queue.Series series, Bound<int> moment, Key frames, CultureInfo culture, float width) {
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

    private static View DurationTrack(DarkroomState room, Seq<(QueuedRender Item, float Start, float End)> spans, Key frames, CultureInfo culture, Option<Key> hover) {
        bool overview = spans.Count > 12;
        AxisRange domain = AxisRange.Validated(0f, spans[^1].End).ThrowIfFail();
        Option<Key> chosen = hover.Filter(key => spans.Exists(span => DarkroomInterface.KeyOf(span.Item.Id) == key)) || room.View.Entry.Map(DarkroomInterface.KeyOf);
        Seq<(QueuedRender Item, Key Key, Option<NodaTime.Duration> Time, bool Away, AxisRange Span)> timings = spans.Map(span => (
            span.Item, Key: DarkroomInterface.KeyOf(span.Item.Id),
            Time: room.Run.Time(span.Item),
            Away: !span.Item.Active || room.View.LeftOut.Contains(span.Item.Id) || room.Run.Skipped(span.Item.Id).IsSome || room.Run.Missing(span.Item.Id).IsSome,
            Span: AxisRange.Validated(span.Start, span.End).ThrowIfFail())).Strict();
        Option<Guid> selected = chosen.Bind(static key => DarkroomInterface.IdOf(key).ToOption());
        Seq<(Key Key, Cue Cue, View Face)> bars = timings.Map(row => {
            string label = (overview ? chosen != Some(row.Key) : row.Span.Span <= 40f) ? ""
                : !row.Item.Active ? DarkroomWords.Write(culture, "Views.Off")
                : row.Away ? DarkroomWords.Write(culture, "Views.LeftOut")
                : row.Time.Map(time => DarkroomWords.FormatSpan(time, culture)).IfNone(() => DarkroomWords.Write(culture, "Night.NoTime"));
            Sizing width = DarkroomInterface.Fixed(row.Span.Span);
            View bar = ViewRows.Bar(room, row.Item, width, row.Away ? Fraction.MinValue : Fraction.MaxValue, selected) with {
                BoxSizing = new BoxSizing(width, DarkroomInterface.Fixed(2f)),
            };
            View face = new View.Flex(PhysicalAxis.Vertical, bar, new View.Text(label) { Role = TypeRole.Note }) { Align = UnitPoint.Center, Gap = Gap.Row };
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
            TrackHeight = new Metric.Points(30f),
            Guides = [],
            Face = Some<Func<(Key Key, Cue Cue, View Face), View>>(static item => item.Face),
        };

    // --- [BANDS]

    public static Seq<Row<DarkroomState>> BandWords(DarkroomState room, TestStrip strip, Option<Spot> spot = default) {
        CultureInfo culture = LocalText.Culture;
        Seq<TestBand> bands = strip.Bands(room);
        Option<int> under = Hovered(room, bands, spot);
        Option<TestBand> hovered = under.Bind(index => bands.Find(band => band.Index == index));
        (string title, Option<string> hint, Option<Scale> limits) = strip.Source switch {
            StripSource.Looks => (DarkroomWords.Write(culture, "Strip.Looks"), DarkroomWords.Write(culture, "Strip.LooksHint"), None),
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
            Row.Show<DarkroomState>("Band", _ => new View.Flex(PhysicalAxis.Horizontal, [new View.Text(title) { Role = TypeRole.Label },
                .. (hovered.Map(static band => band.Label) || hint).Map<View>(static label => new View.Text(label) { Role = TypeRole.Note }).ToSeq(),
            ])),
            .. limits.ToSeq().Bind(scale => Seq(-1, 1).Map(shift => Row.Change(DarkroomWords.Write(culture, shift < 0 ? "Strip.Finer" : "Strip.Wider"),
                (DarkroomState state) => strip.Zoom(scale, shift).Map(next => state.Tooled(Some<PictureTool>(new PictureTool.Strip(next))))))),
            Row.Change(DarkroomWords.Write(culture, "Strip.Leave"), static (DarkroomState state) => state.Tooled(None)),
        ];
    }

    public static Widget Banded(WidgetState<DarkroomState> room, GradedFrame frame, TestStrip strip) {
        DarkroomState state = room.Value;
        Seq<TestBand> bands = strip.Bands(state);
        Option<int> hover = Hovered(state, bands, room.Session.Bind(static session => session.Spot));
        Option<int> initial = strip.Filling.Map(static run => run.Hover).IfNone(hover);
        float progress = strip.Filling.Bind(static run => DarkroomInterface.Move.Easing.At(run.Progress)).Map(static eased => (float)eased.Progress).IfNone(1f);
        float widened = bands.Count < 5 ? 0.45f : 0.34f;
        Seq<float> widths = bands.Map(band => {
            float from = initial.Match(
                Some: hot => bands.Count is 1 ? 1f : hot == band.Index ? widened : (1f - widened) / (bands.Count - 1f),
                None: () => 1f / bands.Count);
            return strip.Filling.Map(to => float.Lerp(from, to.Index == band.Index ? 1f : 0f, progress)).IfNone(from);
        }).Strict();
        Seq<float> ends = widths.Scan(0f, static (edge, width) => edge + width).Strict();
        return Monoid.combine(bands.Zip(ends.Zip(ends.Tail), static (band, edge) => (Band: band, Left: edge.First, Right: edge.Second))
            .Filter(static span => span.Right > span.Left)
            .Map(span => Band(room, frame, strip, span.Band, span.Left, span.Right, bands.Count, hover)));
    }

    private static Widget Band(WidgetState<DarkroomState> room, GradedFrame frame, TestStrip strip, TestBand band, float left, float right, int count, Option<int> hover) {
        DarkroomState state = room.Value;
        Rectangle3d sheet = frame.Camera.Sheet;
        UnitRect crop = new(new UnitPoint(Fraction.Clamped(left), Fraction.MinValue), new UnitPoint(Fraction.Clamped(right), Fraction.MaxValue));
        StateEdit click = new((_, _) => Pick(room, strip, band, hover));
        Widget picture = band.Chain.Match(
            Some: stack => (Widget)new WidgetPart(new CameraPicture(frame.Camera, (typeof(DarkroomStrip), band.Index), (frame, state.Picture.Revision, stack),
                RenderPicture.Shown(PictureCache.Of(room.Document), state, frame, new PictureKind.Graded(stack))) { Clip = Some(crop) }) {
                Input = strip.Filling.IsSome ? new PartInput.Passive() : new PartInput.Press(click),
                Tooltip = band.Label,
            },
            None: () => strip.Filling.IsSome ? Widget.Empty : DarkroomModel.Surface(
                new Rectangle3d(sheet.Plane, new Rhino.Geometry.Interval(sheet.X.ParameterAt(left), sheet.X.ParameterAt(right)), sheet.Y), click));
        Point3d middle = sheet.PointAt((left + right) / 2d, 0d);
        double width = sheet.Width * (right - left);
        WidgetPart edge = WidgetPart.Anchored(middle);
        Scalar point = new Scalar.PointAt(edge);
        ScalarPoint Rail(double x, double y) => ScalarPoint.On(sheet.Plane with { Origin = middle }, x + y * point, 80d * point - y * point);
        WidgetPart dimension = new(
            new Primitive.Path(Rail(-width / 2d, 0d), Rail(width / 2d, 0d)),
            new Primitive.Path(Rail(-width / 2d, -4.5d), Rail(-width / 2d, 4.5d)),
            new Primitive.Path(Rail(width / 2d, -4.5d), Rail(width / 2d, 4.5d))) { Role = WidgetRole.Line };
        WidgetPart label = new(new Primitive.Label(band.Label, Rail(0d, -13d)) {
            Along = Some(count > 8 ? sheet.Plane.YAxis : sheet.Plane.XAxis),
        }) { Role = band.Current || hover == Some(band.Index) ? WidgetRole.Caught : WidgetRole.TickLabel };
        return picture + edge + dimension + label;
    }

    private static Option<int> Hovered(DarkroomState room, Seq<TestBand> bands, Option<Spot> spot)
        => spot.Bind(room.Picture.Projected)
            .Filter(_ => !bands.IsEmpty)
            .Bind(at => bands.At(int.Min(bands.Count - 1, (int)((float)at.X * bands.Count))))
            .Map(static band => band.Index);

    private static IO<Unit> Pick(WidgetState<DarkroomState> room, TestStrip strip, TestBand band, Option<int> hover) {
        RhinoDoc doc = room.Document;
        return IO.lift(DarkroomPlugIn.Clock.GetTimestamp).Bind(Fill).OnMainThread;

        IO<Unit> Fill(long start) {
            bool Active(DarkroomView view) => view.Held<PictureTool.Strip>().Bind(static tool => tool.Bands.Filling).Exists(run => run.Started == start);
            IO<Unit> Advance(Fraction progress)
                => DarkroomState.Write(doc, view =>
                Active(view) || (progress == Fraction.MinValue && view.Held<PictureTool.Strip>().Exists(tool => tool.Bands == strip))
                    ? view with { Tool = Some<PictureTool>(new PictureTool.Strip(strip with { Filling = Some((band.Index, start, hover, progress)) })) }
                    : view);
            IO<Fraction> tick = from progress in IO.liftAsync(async env => {
                await Task.Delay(TimeSpan.FromSeconds(1d / 60d), DarkroomPlugIn.Clock, env.Token).ConfigureAwait(false);
                return Fraction.Clamped((float)(DarkroomPlugIn.Clock.GetElapsedTime(start) / s_fillTime));
            })
                                from shown in Advance(progress)
                                select progress;
            return (from opened in Advance(Fraction.MinValue)
                    from waited in when(room.Theme.ForAll(static theme => theme.Motion == MotionLevel.Full),
                        repeatUntil(tick, static progress => progress == Fraction.MaxValue).Map(static _ => unit)).As()
                    from current in DarkroomState.Of(doc).Read
                    from picked in current.Head.Filter(state => Active(state.View)).Map(state => IO.lift(band.Pick(state)).Bind(static run => run)).IfNone(unitIO)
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
