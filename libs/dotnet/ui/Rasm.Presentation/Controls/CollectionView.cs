using System.Globalization;
using System.Numerics;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FrameComposition {
    public sealed record Filmstrip : FrameComposition;

    public sealed record Slices : FrameComposition {
        public Fraction HoveredShare { get; init; } = new(0.55f);
        public Option<SKSize> SourceSize { get; init; }
    }

    public sealed record Wipe(Bound<Fraction> Position) : FrameComposition {
        public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
    }

    public sealed record Difference : FrameComposition {
        private static readonly StyleRole s_layer = new();

        internal static Look Overlay { get; } = new(s_layer) {
            Rules = new([(s_layer, ViewStyle.Unpainted with { Blend = SKBlender.CreateBlendMode(SKBlendMode.Difference) })]),
        };

        public Option<ColorRamp> Scale { get; init; }
    }
}

public sealed record CollectionView<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component where T : notnull {

    // --- [STATE]

    private static readonly Key s_added = new Key.Named(nameof(Added));
    private static readonly Key s_caption = new Key.Named(nameof(StyleRole.OverlayCaption));
    private static readonly Key s_cancel = new Key.Named(nameof(Act.Cancel));
    private static readonly PlotPlane.Cartesian s_unitPlane = new(new Axis.Linear(AxisRange.Unit), new Axis.Linear(new AxisRange(1f, 0f)));

    public Arrangement Arrangement { get; init; } = new Arrangement.List();
    public FrameComposition Composition { get; init; } = new FrameComposition.Filmstrip();
    public Option<TrackMotion> Motion { get; init; }
    public Option<NodaTime.Duration> Clock { get; init; }
    public Option<Func<T, SKRect>> RegisteredBounds { get; init; }
    public bool Disabled { get; init; }
    public Option<IO<Unit>> Cancelled { get; init; }
    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Func<T, bool> Holds { get; init; } = static _ => true;
    public Option<Func<T, float>> Weight { get; init; }
    public Option<Func<Seq<(T Item, float Start, float End)>, View>> Track { get; init; }
    public Option<Key> Hover { get; init; }
    public Option<Func<Option<T>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<T, IO<Unit>>> Activated { get; init; }
    public Option<Func<T, Edit<string>, IO<Unit>>> Renamed { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public Option<IO<Unit>> Added { get; init; }
    public Option<Func<Seq<Seq<T>>, Transfer>> Lifted { get; init; }
    public Option<Drop> Dropped { get; init; }
    public Factor Aspect { get; init; } = Factor.Unit;
    public bool Numbered { get; init; }
    public bool Follows { get; init; }
    public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    private Seq<T> Current => Items.Value.IfNone([]);

    private Option<Bound<Selection>> Selectable => Disabled ? Chosen.Map(static bound => bound with { Settable = false }) : Chosen;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Projection Projected() => new(Rows(context.Format.Culture), sectioned: Children.IsNone);
        View drawn = Arrangement switch {
            Arrangement.List list => Listed(Projected(), context, list),
            Arrangement.Form or Arrangement.Outline => Listed(Projected(), context, new Arrangement.List { Height = Sizing.Fill, ScrollChosenIntoView = true }),
            Arrangement.Frames frames => Frames(Rows(context.Format.Culture), context, frames),
            Arrangement.Sheets sheets => Sheets(Projected(), context, sheets),
            Arrangement.Gallery gallery => Gallery(Projected(), context, gallery),
            Arrangement.Icons => Segmented(Projected(), static (row, _) => row.Item.Face.Icon.Map(static icon => (View)new Glyph(icon)).IfNone(() => new Text(row.Item.Face.Name))),
            Arrangement.Line or Arrangement.Sentence => Segmented(Projected(), (row, held) => Faced(context, row.Key, row.Item.Face, held, None).Stretched(PhysicalAxis.Horizontal)),
            Arrangement.Table => Tabulated(context),
            Arrangement.Tabs => Tabbed(Projected()),
        };
        View marked = Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;
        return Disabled ? marked.WithState(StyleState.Disabled) : marked;
    }

    // --- [ROWS]

    private sealed class Projection(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, bool sectioned = false) {
        internal Seq<OutlineRow<(T Item, Item<T> Face)>> Rows { get; } = rows;
        internal Seq<Key> Keys { get; } = rows.Map(static row => row.Key).Strict();
        internal HashMap<Key, (OutlineRow<(T Item, Item<T> Face)> Row, int Index)> ByKey { get; } = toHashMap(rows.Map(static (row, index) => (row.Key, (row, index))));
        internal bool Flat => !sectioned || Rows.ForAll(static row => row.Item.Face.Section.IsNone);

        internal Option<T> Find(Key key) => ByKey.Find(key).Map(static entry => entry.Row.Item.Item);

        internal Seq<View> Sectioned(Func<Seq<OutlineRow<(T Item, Item<T> Face)>>, View> draw)
            => Rows.IsEmpty ? [] : Flat ? [draw(Rows)] : toSeq(Rows.GroupAdjacent(static row => row.Item.Face.Section, (section, group) =>
                section.Map<View>(name => new Text(name) {
                    Key = new Key.Named(nameof(StyleRole.Section)).Under(group[0].Key),
                    Role = TypeRole.Label,
                    Style = new(StyleRole.Header),
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
                    Spoken = Accessible.Derived with { Role = AccessRole.Heading },
                }).ToSeq().Add(draw(toSeq(group))))).Flatten();
    }

    private Seq<OutlineRow<(T Item, Item<T> Face)>> Rows(CultureInfo culture) {
        (T Item, Item<T> Face) Paired(T item) => (item, Face(item).In(culture));
        Seq<(T Item, Item<T> Face)> roots = Current.Filter(Holds).Map(Paired);
        return Children.Filter(_ => Arrangement is Arrangement.Outline).Match(
            Some: children => OutlineRow<(T Item, Item<T> Face)>.Flatten(roots, held => children(held.Item).Map(Paired),
                held => Identity(held.Item), (_, key) => !Find.Terms.IsEmpty || Opened(key),
                Find.Terms.IsEmpty ? None : Some<Func<(T Item, Item<T> Face), bool>>(held => Find.Matches(held.Face, culture))),
            None: () => roots.Filter(held => Arrangement is Arrangement.Tabs || Find.Matches(held.Face, culture))
                .Map(held => new OutlineRow<(T Item, Item<T> Face)>(held, Identity(held.Item), 0, DisclosureState.Leaf))).Strict();
    }

    private View Listed(Projection projection, Context context, Arrangement.List list) {
        Part.Choose choose = Chooser(projection) with {
            Reveal = list.ScrollChosenIntoView,
            Toggles = list.ExpandSelection,
            Highlighted = toHashSet(Hover.ToSeq()),
        };
        float extent = (list.RowHeight.Definite(context.Theme) || list.Thumbnail.Bind(thumb => thumb.Height.Definite(context.Theme))).IfNone(context.Theme.Control);
        float Estimate(Key key) => projection.ByKey.Find(key).Filter(entry => Opened(entry.Row.Key))
            .Map(entry => extent + entry.Row.Item.Face.Body.Count * context.Theme.Control * 2f).IfNone(extent);
        View Row(OutlineRow<(T Item, Item<T> Face)> row) => Element(context, row, Held([row.Item.Item]), list);
        AccessRole role = Children.IsSome ? AccessRole.Tree : AccessRole.List;
        List Window(List rows) => rows with {
            Estimate = Some(Estimate),
            Anchor = Selection.Of(Chosen).Lead,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
        Scroll Viewport(View content) => new(PhysicalAxis.Vertical, content) {
            KeepsEnd = Follows,
            BoxSizing = new BoxSizing(Sizing.Fill, list.Height),
            Style = new(StyleRole.Flex) { States = list.Compact ? [StyleState.Compact] : [] },
        };
        bool fixedRows = list.Separators || list.RowHeight.Stretches;
        View scroll = !fixedRows && Added.IsNone && projection.Flat
            ? Viewport(Window(choose.Listed(PhysicalAxis.Vertical, key => projection.ByKey.Find(key).Map(entry => Row(entry.Row)).IfNone(static () => new Layers())) with {
                Behavior = Transfers(choose) with { Part = Disabled ? None : Some<Part>(choose) },
                Spoken = Accessible.Derived with { Role = role },
            }))
            : choose.Drawn(member => Viewport(new Flex(PhysicalAxis.Vertical, projection.Sectioned(section => fixedRows
                ? new Flex(PhysicalAxis.Vertical, section.Map(row => Seq(member(Row(row), row.Key)))
                    .Intersperse(list.Separators ? Seq(Divider(PhysicalAxis.Vertical)) : []).Flatten()) {
                    Gap = Gap.Row,
                    BoxSizing = new BoxSizing(Sizing.Fill, list.RowHeight.Stretches ? new Sizing.Grow(Factor.Clamped(section.Count)) : Sizing.Content),
                }
                : Window(new List(PhysicalAxis.Vertical, section.Map(static row => row.Key).Strict(), key =>
                    projection.ByKey.Find(key).Map(entry => member(Row(entry.Row), key)).IfNone(static () => new Layers())))) + Addition.ToSeq()) {
                Gap = Gap.Row,
                BoxSizing = new BoxSizing(Sizing.Fill, list.RowHeight.Stretches ? Sizing.Fill : Sizing.Content),
            }) with {
                Behavior = Transfers(choose),
                Spoken = Accessible.Derived with { Role = role },
            });
        return list.Height is Sizing.Fixed ? scroll : Resized(scroll, projection.Rows.Count * context.Theme.Control);
    }

    private View Resized(View list, float full)
        => (from layout in Layout.Filter(_ => !Disabled)
            let key = Unfolding(new Key.Named(nameof(SessionLayout.Sized)))
            from range in AxisRange.Validated(full, 0f).ToOption()
            let plane = new PlotPlane.Track(PhysicalAxis.Vertical, new Axis.Linear(range))
            let length = layout.Sized.Find(key)
            select (View)new Flex(PhysicalAxis.Vertical,
                length.Bind(static held => Metric.Points.Validated(held).ToOption())
                    .Map(held => list with { BoxSizing = list.BoxSizing with { Height = new Sizing.Fixed(held) } }).IfNone(list),
                (Form.Resizer(Form.Sized(key, layout, Relaid), key, Items.Name, length.IfNone(full), Some(full), plane) with {
                    Face = static (_, _) => new Layers { Style = new(StyleRole.Grip) }.Stretched(PhysicalAxis.Horizontal),
                }).Drawn(plane) with {
                    BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
                }) {
                BoxSizing = list.BoxSizing,
            }).IfNone(list);

    private Flex Element(Context context, OutlineRow<(T Item, Item<T> Face)> row, Snapshot<T> held, Arrangement.List list) {
        (T item, Item<T> face) = row.Item;
        bool open = Opened(row.Key);
        Option<BoxSizing> thumbnail = list.Thumbnail.Filter(_ => face.Picture.IsSome);
        Seq<View> leading = (Children.IsSome, face.Body.IsEmpty) switch {
            (true, _) => row.Indented(Toggling),
            (false, false) => [DisclosureState.Of(open).Drawn(Toggling(row.Key), row.Key)],
            (false, true) => [],
        };
        View line = new Flex(PhysicalAxis.Horizontal, leading.Add(Faced(context, row.Key, face, held, thumbnail))
            + (Children.IsSome ? face.Section.Map<View>(static section => new Text(section) { Role = TypeRole.Note }).ToSeq() : [])
            + Children.Map(children => children(item).Count).Filter(static count => count > 0)
                .Map<View>(count => new Text(count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }).ToSeq()
            + (face.Presentation.IsSome || thumbnail.IsSome ? [] : Trailing(row.Key, face, held))
            + Removal(row).ToSeq()) {
            Align = UnitPoint.Leading,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
        return new(PhysicalAxis.Vertical, line.Cons(open ? Bodied(face, held, row.Key, Layout, Relaid, Pictures) : [])) {
            BoxSizing = new BoxSizing(Sizing.Fill, list.RowHeight) { Sticks = row.Disclosure.Expanded.Map(static _ => PhysicalAxis.Vertical) },
            Style = Look.None with { States = Marks(face) },
            Behavior = Behavior.None with { Menu = Acting(face.Actions, item) },
            Spoken = Accessible.Derived with {
                Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.ListItem,
                Label = face.Name,
                Expanded = Children.IsSome || face.Body.IsEmpty ? row.Disclosure.Expanded : open,
                Collection = new AccessSet { Level = Children.IsSome ? row.Depth + 1 : None },
            },
        };
    }

    private Seq<View> Trailing(Key key, Item<T> face, Snapshot<T> held)
        => face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
            + face.Value.Map(value => Form.Control(value, held).LabelledBy(key.Caption())).ToSeq()
            + (Arrangement is Arrangement.List { ExpandSelection: true } ? [] : Actioned(face.Actions, held));

    private View Faced(Context context, Key key, Item<T> face, Snapshot<T> held, Option<BoxSizing> thumbnail) {
        Key label = key.Caption();
        View caption = Captioned(held, face, new Text(Find.Marked(face.Name, context.Format.Culture)) { Key = label, Role = TypeRole.Label, MaxLines = 1 });
        Option<View> picture = face.Picture.Map(picture => LivePicture.Pictured(picture, Pictures));
        Option<View> toggle = face.On.Map(on => Form.Control(on, held).LabelledBy(label));
        Option<View> Value() => face.Value.Map(field => Form.Control(field, held).LabelledBy(label));
        return face.Presentation.Map(draw => draw((caption, picture, toggle, Value())))
            .IfNone(() => (from size in thumbnail
                           from shown in picture
                           select Proof(face, held, size, shown, caption, toggle, Value()))
                .IfNone(() => new Flex(PhysicalAxis.Horizontal,
                    face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
                    + picture.ToSeq()
                    + Seq(caption)
                    + Caption(face.Note, TypeRole.Note)
                    + Caption(face.Reading, TypeRole.Value)
                    + toggle.ToSeq()) {
                    Align = UnitPoint.Leading,
                }));
    }

    private static Flex Proof(Item<T> face, Snapshot<T> held, BoxSizing size, View picture, View caption, Option<View> toggle, Option<View> value)
        => new(PhysicalAxis.Horizontal,
            new Layers(picture.Grown().Cons(face.Progress.Bind(Edge).ToSeq())) {
                Align = UnitPoint.BottomLeading,
                BoxSizing = size,
                Style = new(StyleRole.Well),
            },
            new Flex(PhysicalAxis.Horizontal, toggle.ToSeq().Add(new Flex(PhysicalAxis.Vertical,
                Seq(
                    new Flex(PhysicalAxis.Horizontal, caption.Stretched(PhysicalAxis.Horizontal).Cons(Caption(face.Reading, TypeRole.Value))) { Align = UnitPoint.Leading }
                        .Stretched(PhysicalAxis.Horizontal),
                    new Flex(PhysicalAxis.Horizontal, value.ToSeq() + Caption(face.Note, TypeRole.Note)) { Align = UnitPoint.Leading }
                        .Stretched(PhysicalAxis.Horizontal))
                + Actioned(face.Actions.Filter(static action => action.Emphasis == Emphasis.Primary), held)) { Gap = Gap.Inner }
                .Stretched(PhysicalAxis.Horizontal))) { Align = UnitPoint.Start }.Stretched(PhysicalAxis.Horizontal)) {
            Align = UnitPoint.Leading,
        };

    private static Option<View> Edge(Progress progress)
        => progress switch {
            Progress.Running running => running.Share.Map(static share => Reading.Track(share, None, [], PhysicalAxis.Horizontal)),
            Progress.Failed => Some(Reading.Track(Fraction.MaxValue, None, [StyleState.Refused], PhysicalAxis.Horizontal)),
            Progress.Waiting or Progress.Done => None,
        };

    private static Seq<View> Caption(Option<string> text, TypeRole role)
        => text.Map<View>(value => new Text(value) { Role = role, MaxLines = 1, Style = new(StyleRole.Caption) }).ToSeq();

    private static HashSet<StyleState> Marks(Item<T> face)
        => (face.Omitted, face.Progress.Exists(static progress => progress is Progress.Failed)) switch {
            (true, true) => [StyleState.Muted, StyleState.Refused],
            (true, false) => [StyleState.Muted],
            (false, true) => [StyleState.Refused],
            (false, false) => [],
        };

    internal static Seq<View> Bodied(Item<T> face, Snapshot<T> held, Key key, Option<SessionLayout> layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid,
        Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures)
        => face.Body.IsEmpty ? [] : [new Form<T>(held, face.Body) { Layout = layout.IfNone(() => new SessionLayout(key)), Relaid = relaid, Pictures = pictures }];

    private static Seq<View> Actioned(Seq<Command<T>> actions, Snapshot<T> held)
        => actions.IsEmpty
            ? []
            : [new View.Layers(new Strip<T>(actions.Map(static action => (Row<T>)action), held) { Axis = PhysicalAxis.Horizontal }) { Style = new(StyleRole.Actions) }];

    // --- [TILES]

    private View Captioned(Snapshot<T> held, Item<T> face, View caption)
        => (from rename in Renamed
            where !Disabled
            from item in held.Targets.Head
            let name = new Bound<string>(Identity(item), face.Name, Some(face.Name), edit => rename(item, edit)) { Settable = true, Format = Items.Format }
            select caption with {
                Behavior = caption.Behavior with { Part = new Part.Enter(name, new TextRules()) },
                Spoken = Accessible.Derived with { Role = AccessRole.TextBox, Label = name.Name, Value = name.Value.Map(static text => (AccessValue)new AccessValue.Text(text)) },
            }).IfNone(caption);

    private View Carded(OutlineRow<(T Item, Item<T> Face)> row, int index, BoxSizing sizing, Look style, Arrangement.Frames? film = null,
        Option<Look> overlay = default, Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default, Option<View> pictureOverride = default) {
        Snapshot<T> held = Held([row.Item.Item]);
        Item<T> face = row.Item.Face;
        Option<Shortcut> shortcut = !Disabled && Numbered && ConsoleKey.D1 + index <= ConsoleKey.D9
            ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + index) { Modifiers = KeyModifiers.None })
            : None;
        View name = Captioned(held, face, new Text(face.Name) { Role = TypeRole.Label, MaxLines = 1 });
        bool callout = Arrangement is Arrangement.Sheets { Callout.IsSome: true };
        Option<View> caption = callout ? None : Some(name);
        Seq<View> body = Arrangement is Arrangement.Sheets ? [] : Bodied(face, held, row.Key, Layout, Relaid, Pictures);
        Item<T> shown = Arrangement is Arrangement.Sheets || film is { CaptionMin.IsSome: true }
            ? face with { Actions = [], Note = callout ? None : face.Note }
            : face;
        View card = Card(shown, held, body, shortcut, Pictures, caption, overlay, film?.CaptionAlignment, footprint, policy, pictureOverride);
        return card with {
            BoxSizing = sizing,
            Style = style,
            Behavior = card.Behavior with { Menu = Acting(face.Actions, row.Item.Item) },
        };
    }

    private View Gallery(Projection projection, Context context, Arrangement.Gallery gallery) {
        Seq<OutlineRow<(T Item, Item<T> Face)>> rows = projection.Rows;
        float basis = gallery.Tile.Based(context.Theme.Control * (float)Aspect, context.Width, context.Theme);
        float gap = gallery.Spacing.Map(context.Theme.Points).IfNone(context.Theme.Points(Gap.Group));
        Option<(int Columns, float Width, float Height, float Caption)> fitted = gallery.Fit.Filter(_ => !rows.IsEmpty)
            .Map(fit => {
                float height = context.Theme.Points(fit.Height);
                float caption = context.Theme.Points(fit.Caption);
                float aspect = (float)fit.Aspect;
                return Enumerable.Range(1, rows.Count).Select(columns => {
                    int down = (rows.Count - 1) / columns + 1;
                    float width = float.Max(0f, float.Min((context.Width - gap * (columns - 1)) / columns,
                        ((height - gap * (down - 1)) / down - caption) * aspect));
                    return (Columns: columns, Width: width, Height: width / aspect + caption, Caption: caption);
                }).MaxBy(static grid => grid.Width);
            });
        int count = fitted.Map(static fit => fit.Columns).IfNone(() => basis > 0f
            ? int.Clamp(int.CreateSaturating(context.Width / basis), 1, int.Max(2, rows.Count))
            : 1);
        Sizing track = fitted.Map<Sizing>(static fit => new Sizing.Fixed(new Metric.Points(fit.Width))).IfNone(Sizing.Fill);
        Tracks columns = new(toSeq(Enumerable.Repeat(track, count)));
        Look spacing = gallery.Spacing.Map(metric => new Look(StyleRole.Flex) {
            Rules = new([(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, metric)] })]),
        }).IfNone(Look.None);
        float cellWidth = fitted.Map(static fit => fit.Width).IfNone(() => float.Max(1f, (context.Width - gap * int.Max(0, count - 1)) / count));
        float rowExtent = fitted.Map(static fit => fit.Height)
            .IfNone(() => gallery.RowHeight.Map(fn => context.Theme.Points(fn(1))).IfNone(() => cellWidth / (float)Aspect));
        SKSize available = new(context.Width, rowExtent);
        SKSize tile = gallery.Envelope(context.Theme, available, rows.Count);
        SKSize hero = gallery.FillOdd ? gallery.Envelope(context.Theme, available, rows.Count, hero: true) : tile;
        Part.Choose choose = Chooser(projection);
        bool hideCaption = fitted.Exists(static fit => fit.Caption <= 0f);
        View CardAt(OutlineRow<(T Item, Item<T> Face)> row, int index, int span) {
            BoxSizing sizing = fitted.Map(fit => new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Points(fit.Height))))
                .IfNone(() => gallery.RowHeight.Map(height => new BoxSizing(Sizing.Fill, new Sizing.Fixed(height(span))))
                    .IfNone(BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Clamped((float)Aspect * span) }));
            OutlineRow<(T Item, Item<T> Face)> shown = hideCaption
                ? row with { Item = (row.Item.Item, row.Item.Face with { Name = "", Note = None, Value = None, On = None, Actions = [] }) }
                : row;
            View card = Carded(shown, index, sizing, new Look(StyleRole.Card), footprint: span > 1 ? hero : tile, policy: gallery.Footprint);
            return card with { Spoken = card.Spoken with { Label = row.Item.Face.Name } };
        }

        return !gallery.FillOdd && Added.IsNone && projection.Flat
            ? new Scroll(PhysicalAxis.Vertical, choose.Listed(PhysicalAxis.Vertical, key => projection.ByKey.Find(key)
                .Map(entry => CardAt(entry.Row, entry.Index, 1)).IfNone(static () => new Layers())) with {
                Across = columns,
                Extent = new Metric.Points(float.Max(1f, rowExtent)),
                Anchor = Selection.Of(Chosen).Lead,
                Style = spacing,
                Align = UnitPoint.Center,
                Behavior = Transfers(choose) with { Part = Disabled ? None : Some<Part>(choose) },
            }).Grown()
            : choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
                new Flex(PhysicalAxis.Vertical, projection.Sectioned(section => new Grid(columns, [section.Map((row, index) => {
                    int span = gallery.FillOdd && count >= 2 && index is 0 && (int.IsOddInteger(section.Count) || !Find.Terms.IsEmpty) ? 2 : 1;
                    View card = CardAt(row, index, span);
                    return member(card with { BoxSizing = card.BoxSizing with { Span = new CellSpan(span, 1) } }, row.Key);
                })]) { Style = spacing, Align = UnitPoint.Center }.Stretched(PhysicalAxis.Horizontal)) + Addition.ToSeq()) {
                    Gap = Gap.Group,
                    Style = spacing,
                    Align = UnitPoint.Center,
                }.Stretched(PhysicalAxis.Horizontal)) {
                Behavior = Transfers(choose),
            }.Grown());
    }

    // --- [FRAMES]

    private View Frames(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Context context, Arrangement.Frames frames) {
        SolvedTheme theme = context.Theme;
        Seq<(OutlineRow<(T Item, Item<T> Face)> Row, float Weight)> weighted = rows
            .Map(row => (Row: row, Weight: Weight.Map(weight => weight(row.Item.Item)).IfNone(1f)))
            .Filter(static item => item.Weight is > 0f and < float.PositiveInfinity).Strict();
        Projection shown = new(weighted.Map(static item => item.Row).Strict());
        Part.Choose choose = Chooser(shown);
        int count = shown.Keys.Count;
        Option<int> lead = Selection.Of(Chosen).Lead.Bind(shown.ByKey.Find).Map(static entry => entry.Index);
        Option<int> over = Disabled ? None
            : (Hover || context.Hovered.Bind(path => path.Find(shown.ByKey.ContainsKey))).Bind(shown.ByKey.Find).Map(static entry => entry.Index);
        float width = BoxSizing.Width.Based(context.Width, context.Width, theme);
        return frames.Compact.Match(
            Some: compact => context.Width < theme.Points(compact.BelowWidth)
                ? Compose(compact.Compact)
                : new Fitted(Compose(frames) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = new Limits(compact.BelowHeight, None) }) },
                    Compose(compact.Compact)) { Along = PhysicalAxis.Vertical },
            None: () => Compose(frames));

        View Compose(Arrangement.Frames film) {
            SKSize Size(float units, float minimum = 1f) {
                float available = float.Max(minimum, width);
                return new(available, float.Max(1f, film.Height.Based(theme.Control * units, available, theme)));
            }

            return Composition switch {
                FrameComposition.Wipe wipe when count >= 2 => Wiped(film, wipe, shown.Rows[0], shown.Rows[1], Size(6f), context),
                FrameComposition.Difference difference when count >= 2 => Difference(film, difference, shown.Rows[0], shown.Rows[1], Size(6f), context),
                FrameComposition.Slices slices when count > 0 => Strip(film, Size(4f), slices),
                FrameComposition.Filmstrip or FrameComposition.Slices or FrameComposition.Wipe or FrameComposition.Difference => Strip(film, Size(1f, 0f), None),
            };
        }

        View Strip(Arrangement.Frames film, SKSize size, Option<FrameComposition.Slices> slices) {
            bool preserve = film.PreserveWidths && Weight.IsNone;
            bool square = film.Height.Definite(theme).Exists(static height => height is 0f);
            Option<View> addition = Addition.Filter(_ => slices.IsNone).Map(add => preserve ? add with {
                BoxSizing = FixedSize(new SKSize(size.Height, size.Height)),
            } : add);
            (float spacing, float extent, TrackPartition partition) = slices.Match(
                Some: slice => {
                    float gap = film.Spacing.Map(theme.Points).IfNone(1f);
                    float limit = 1f - (count - 1) * float.Min(0.08f, (float)Fraction.Half / count);
                    TrackPartition target = over.Map(index => TrackPartition.Focused(count, index, Fraction.Clamped(float.Clamp(slice.HoveredShare, 1f / count, limit))))
                        .IfNone(() => TrackPartition.Equal(count));
                    return (gap, float.Max(1f, Layouts.WithoutGaps(size.Width, gap, count)), target);
                },
                None: () => Filmstrip(film, size, theme, weighted.Map(static item => item.Weight), lead, over, addition.IsSome));
            TrackPartition sampled = SamplePartition(partition, theme);
            Seq<(float Start, float End)> spans = extent <= 0f ? []
                : (slices.IsSome ? sampled.PixelSpans(0f, extent) : sampled.Spans).Strict();
            Seq<float> widths = spans.Map(span => float.Max(1f, (span.End - span.Start) * extent)).Strict();
            SKSize footprint = slices.Match(
                Some: slice => slice.SourceSize.IfNone(new SKSize(extent, size.Height)),
                None: () => film.Envelope(theme, size, count, film.Footprint.Overshoot));
            Look band = new(StyleRole.Flex) {
                Rules = new([(StyleRole.Flex, ViewStyle.Unpainted with {
                    Lengths = preserve || slices.IsSome
                        ? [(StyleLength.Gap, new Metric.Points(spacing)), (StyleLength.Inset, new Metric.Points(0f))]
                        : [(StyleLength.Gap, new Metric.Points(spacing))],
                })]),
            };
            BoxSizing sizing = slices.IsSome ? FixedSize(size)
                : new BoxSizing(new Sizing.Fixed(new Metric.Points(Layouts.Summed(widths + addition.Map(_ => size.Height).ToSeq(), spacing))), Sizing.Content);
            return choose.Drawn(member => FrameSurface(new Flex(PhysicalAxis.Horizontal, shown.Rows.Map((row, index) =>
                member(Tile(row, index, widths[index]), row.Key)) + addition.ToSeq()) {
                BoxSizing = sizing,
                Style = band,
            }, TrackFor(shown.Rows, widths, spacing), square ? Sizing.Content : film.Height, Transfers(choose), context));

            View Tile(OutlineRow<(T Item, Item<T> Face)> row, int index, float length) {
                bool active = lead == Some(index);
                bool hovered = over == Some(index);
                bool caption = film.CaptionMin.ForAll(minimum => (slices.IsSome || preserve ? length >= theme.Points(minimum) : length > theme.Points(minimum))
                    && (slices.IsSome || active || hovered || Weight.IsSome));
                Option<Look> overlay = film.CaptionMin.Map(_ => new Look(StyleRole.OverlayCaption) {
                    Opacity = caption ? Fraction.MaxValue : Fraction.MinValue,
                    Rules = theme.Motion == MotionLevel.None
                        ? StyleSheet.Empty
                        : new([(StyleRole.OverlayCaption, new ViewStyle { Transition = theme.Timing.Fade })]),
                });
                Look style = new(StyleRole.Card) {
                    Rules = new([(StyleRole.Card, new ViewStyle {
                        Within = caption ? [] : [(StyleRole.OverlayCaption, new ViewStyle { Opacity = Fraction.MinValue })],
                        Lengths = [(StyleLength.Inset, new Metric.Points(0f))],
                    })]),
                    States = Marks(row.Item.Face)
                        .Union(slices.IsSome && active ? [StyleState.Chosen] : [])
                        .Union(slices.IsSome && hovered ? [StyleState.Hovered] : [])
                        .Union(Disabled ? [StyleState.Disabled] : []),
                };
                BoxSizing tile = FixedSize(new SKSize(length, square ? length : size.Height)) with { Aspect = square ? Some(Factor.Unit) : None };
                return Carded(row, index, tile, style, film, overlay, square ? new SKSize(length, length) : footprint, film.Footprint,
                    slices.Map(_ => Registered(row, spans[index], footprint, film.Footprint, PhysicalAxis.Horizontal)));
            }
        }
    }

    private TrackPartition SamplePartition(TrackPartition target, SolvedTheme theme)
        => theme.Motion == MotionLevel.None
            ? target
            : (from motion in Motion
               where motion.Value.Count == target.Count
               let sample = motion.Sample(Clock.IfNone(NodaTime.Duration.Zero))
               select sample.Value).IfNone(target);

    private (float Spacing, float Extent, TrackPartition Partition) Filmstrip(Arrangement.Frames film, SKSize size, SolvedTheme theme,
        Seq<float> weights, Option<int> lead, Option<int> over, bool adding) {
        int count = weights.Count;
        float rest = float.Max(1f, film.Rest.Based(size.Height, size.Width, theme));
        float least = float.Max(1f, film.Rest.Limits.Solved(theme).Least);
        float selected = film.Chosen.Map(theme.Points).IfNone(float.Max(rest, size.Height * (float)Aspect));
        float hoverDelta = film.Hovered.Map(theme.Points).IfNone(float.Max(0f, (selected - rest) * (float)Fraction.Half));
        float gap = film.Spacing.Map(theme.Points).IfNone(() => theme.Points(Gap.Cell));
        bool dense = Weight.IsNone && !film.PreserveWidths && least < rest &&
            count * rest + (lead.IsSome ? float.Max(0f, selected - rest) : 0f) > Layouts.WithoutGaps(size.Width, gap, count);
        float spacing = dense ? film.DenseGap.Map(theme.Points).IfNone(gap) : gap;
        float room = float.Max(0f, Layouts.WithoutGaps(size.Width, spacing, count) - (adding ? size.Height + spacing : 0f));
        double totalWeight = weights.Sum(static weight => (double)weight);
        float Clamped(float width) => float.Clamp(width, least, float.Max(rest, least));
        float basis = Clamped((room - (lead.IsSome ? selected : 0f)) / int.Max(1, count - (lead.IsSome ? 1 : 0)));
        int? hovered = over.ToNullable();
        Seq<Option<float>> fixedWidths = weights.Map((weight, index) => (Weight.IsSome, lead == Some(index), dense, hovered) switch {
            (true, _, _, _) => Some((float)(room * (weight / totalWeight))),
            (false, true, _, _) => Some(selected),
            (false, false, false, int at) when at == index => Some(rest + float.Max(0f, hoverDelta)),
            (false, false, false, _) => Some(rest),
            (false, false, true, int at) when at == index => Some(float.Max(basis, film.Magnified.Map(theme.Points).IfNone(rest))),
            (false, false, true, int at) => film.Neighbours.At(int.Abs(index - at) - 1).Map(metric => float.Max(basis, theme.Points(metric))),
            (false, false, true, null) => None,
        }).Strict();

        (int elastic, float fixedTotal) = fixedWidths.Fold((Elastic: 0, Fixed: 0f), static (totals, width) =>
            (totals.Elastic + (width.IsNone ? 1 : 0), totals.Fixed + width.IfNone(0f)));
        float normal = elastic is 0 ? rest : Clamped((room - fixedTotal) / elastic);
        float excess = fixedTotal - (count - elastic) * least;
        float reduction = dense && excess > 0f ? float.Clamp((room - count * least) / excess, 0f, 1f) : 1f;
        float Reduced(float width) => float.Lerp(least, float.Max(least, width), reduction);
        Seq<float> widths = fixedWidths.Map(width => float.Max(least, dense ? width.Map(Reduced).IfNone(normal) : width.IfNone(normal))).Strict();
        return (spacing, Layouts.Summed(widths, 0f), TrackPartition.FromWidths(widths));
    }

    private View Wiped(Arrangement.Frames film, FrameComposition.Wipe wipe, OutlineRow<(T Item, Item<T> Face)> before,
        OutlineRow<(T Item, Item<T> Face)> after, SKSize size, Context context) {
        PhysicalAxis along = wipe.Along;
        TrackPartition partition = SamplePartition(TrackPartition.FromEdges([0f, wipe.Position.Value.IfNone(Fraction.Half), 1f]), context.Theme);
        float split = partition.Edges[1];
        View Layer(OutlineRow<(T Item, Item<T> Face)> row, float start, float end) {
            Sizing length = new Sizing.Fixed(new Metric.Points(along.Of(size) * (end - start)));
            return Registered(row, (start, end), size, film.Footprint, along) with {
                Key = row.Key,
                BoxSizing = along.Map(horizontal: new BoxSizing(length, Sizing.Fill), vertical: new BoxSizing(Sizing.Fill, length)),
            };
        }

        View curtain = new Flex(along, Layer(before, 0f, split), Layer(after, split, 1f)) {
            Style = new(StyleRole.Flex) {
                Rules = new([(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, new Metric.Points(0f))] })]),
            },
        }.Grown();
        View needle = new Mark(new Figure.Path([along.With(Vector2.Zero, split), along.With(Vector2.One, split)])) { Style = new(StyleRole.Needle) };
        Grips<Fraction> grip = Grips.Fixed(Lens<Fraction, Vector2>.New(
            at => along.With(UnitPoint.Center.Vector, at), to => _ => Fraction.Clamped(along.Of(to))));
        View divider = new Part.Drag<Fraction>(Disabled ? wipe.Position with { Settable = false } : wipe.Position, grip) {
            Ground = CursorShape.Resizing(along),
        }.Drawn(s_unitPlane, needle).Grown();
        View captions = new Flex(PhysicalAxis.Horizontal, Overlay(before.Item.Face.Name), new Layers().Stretched(PhysicalAxis.Horizontal), Overlay(after.Item.Face.Name)) {
            Align = UnitPoint.Bottom,
        }.Grown();
        return Compared(new Layers(curtain, divider, captions), AccessRole.Group, $"{before.Item.Face.Name} / {after.Item.Face.Name}",
            [before, after], size, split, film.Height, context);
    }

    private View Difference(Arrangement.Frames film, FrameComposition.Difference difference, OutlineRow<(T Item, Item<T> Face)> before,
        OutlineRow<(T Item, Item<T> Face)> after, SKSize size, Context context) {
        View first = Registered(before, (0f, 1f), size, film.Footprint, PhysicalAxis.Horizontal);
        View second = Registered(after, (0f, 1f), size, film.Footprint, PhysicalAxis.Horizontal, difference.Scale);
        View blended = new Layers(second) { Style = FrameComposition.Difference.Overlay }.Grown();
        View caption = new Flex(PhysicalAxis.Horizontal, Overlay($"{before.Item.Face.Name} \u2212 {after.Item.Face.Name}")) { Align = UnitPoint.BottomLeading }.Grown();
        return Compared(new Layers(first, blended, caption), AccessRole.Image, $"{before.Item.Face.Name} - {after.Item.Face.Name}",
            [before, after], size, Fraction.Half, film.Height, context);
    }

    private static Text Overlay(string label) => new(label) { Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.OverlayCaption) };

    private static BoxSizing FixedSize(SKSize size) => new(new Sizing.Fixed(new Metric.Points(size.Width)), new Sizing.Fixed(new Metric.Points(size.Height)));

    private View Compared(Layers stage, AccessRole role, string label, Seq<OutlineRow<(T Item, Item<T> Face)>> rows, SKSize size, float split, Sizing height, Context context)
        => FrameSurface(stage with {
            BoxSizing = FixedSize(size),
            Style = new(StyleRole.Card) { States = Disabled ? [StyleState.Disabled] : [] },
            Spoken = Accessible.Derived with { Role = role, Label = label },
        }, TrackFor(rows, [size.Width * split, size.Width * (1f - split)], 0f), height, Behavior.None, context);

    private View Registered(OutlineRow<(T Item, Item<T> Face)> row, (float Start, float End) span, SKSize size, FootprintPolicy policy,
        PhysicalAxis along, Option<ColorRamp> scale = default) {
        (T item, Item<T> face) = row.Item;
        SKRect Crop(SKRect bounds) {
            float start = along.Of(bounds.Location);
            float end = along.End(bounds);
            float low = float.Lerp(start, end, span.Start);
            return along.Spanned(bounds, low, float.Lerp(start, end, span.End) - low);
        }

        View Projected(ItemPicture picture) {
            View frame = LivePicture.Pictured(picture, Pictures, size, policy);
            View shown = frame is LivePicture live ? live with { Rules = live.Rules with { Scale = scale } } : frame;
            AxisRange domain = along.Map(horizontal: new AxisRange(span.Start, span.End), vertical: new AxisRange(span.End, span.Start));
            return s_unitPlane.WithDomain(along, domain).Map(plane =>
                new Plotted(plane, new Pinned(Vector2.Zero, shown.Grown()) { Span = Vector2.One }).Grown()).IfNone(shown.Grown);
        }

        return face.Picture.Filter(_ => span.End > span.Start).Map(picture => picture switch {
            ItemPicture.Still still => new Image(still.Source) {
                Rules = new ImageRules {
                    Fit = ImageFit.Cover,
                    Scale = scale,
                    Footprint = size,
                    FootprintPolicy = policy,
                    Source = Crop(RegisteredBounds.Map(read => read(item)).IfNone(still.Source.Info.Rect)),
                },
            }.Grown(),
            ItemPicture.Drawn or ItemPicture.Live => Projected(picture),
        }).IfNone(static () => new Layers { Style = new(StyleRole.Well) }.Grown());
    }

    private Option<View> TrackFor(Seq<OutlineRow<(T Item, Item<T> Face)>> shown, Seq<float> widths, float spacing)
        => Track.Filter(_ => !shown.IsEmpty).Map<View>(draw => {
            Ruler ruler = Ruler.Of(widths, spacing);
            Seq<(T Item, float Start, float End)> spans = shown.Map((row, index) => {
                (float start, float extent) = ruler.At(index);
                return (row.Item.Item, start, start + extent);
            }).Strict();
            View below = draw(spans);
            return new Layers(below.Stretched(PhysicalAxis.Horizontal)) {
                BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(ruler.Total)), Sizing.Content),
            };
        });

    private View FrameSurface(View primary, Option<View> track, Sizing height, Behavior transfers, Context context) {
        View content = track.Map<View>(below => new Flex(PhysicalAxis.Vertical, primary, below) {
            Style = new(StyleRole.Flex) { Rules = new([(StyleRole.Flex, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(0f))] })]) },
        }).IfNone(primary);
        View scrolled = new Scroll(PhysicalAxis.Horizontal, content) {
            BoxSizing = new BoxSizing(Sizing.Fill, track.IsSome ? Sizing.Content : height),
            Behavior = transfers,
        };
        return Cancelled.Filter(_ => !Disabled).Map<View>(cancel => new Flex(PhysicalAxis.Horizontal, scrolled, Form.Dismiss(cancel) with {
            Key = s_cancel,
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, nameof(Act.Cancel)),
                Shortcut = new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None },
            },
        }) {
            Align = UnitPoint.Center,
            BoxSizing = scrolled.BoxSizing,
        }).IfNone(scrolled);
    }

    private View Sheets(Projection projection, Context context, Arrangement.Sheets sheets) {
        SolvedTheme theme = context.Theme;
        float rail = theme.Points(Gap.Cell);
        float labelRoom = 7f * theme.Control;
        Option<Side> callout = sheets.Callout.Map(side => side.Axis == PhysicalAxis.Horizontal && context.Width < labelRoom * 2f + rail
            ? Side.Bottom : side);
        bool beside = callout.Exists(static side => side.Axis == PhysicalAxis.Horizontal);
        float offered = callout == sheets.Callout ? context.Width * (float)sheets.WidthShare : context.Width;
        float width = float.Min(theme.Points(sheets.Width), beside ? float.Min(offered, context.Width - labelRoom - rail) : offered);
        return ProjectedCard.Fit(sheets.Aspect, sheets.Tilt, new SKSize(width, float.PositiveInfinity))
            .Map(projected => DrawSheets(projection, theme, sheets, projected, callout))
            .IfNone(() => Listed(projection, context, new Arrangement.List()));
    }

    private View DrawSheets(Projection projection, SolvedTheme theme, Arrangement.Sheets sheets, ProjectedCard projected, Option<Side> callout) {
        float footprint = projected.Size.Height;
        float pitch = sheets.Pitch.Clamped(footprint, theme);
        float rise = sheets.Rise.Map(theme.Points).IfNone(0f);
        float beat = theme.Points(Gap.Row);
        float dot = theme.Points(Gap.Cell);
        BoxSizing marker = FixedSize(new SKSize(dot, dot));
        Stroke guide = new(new ColorValue.Ink(Ink.Soft)) {
            Patterns = PathEffect.Dash.Validated([beat, beat]).ToOption().Map(static dash => Seq<PathEffect>(dash)).ToSeq(),
        };
        View rail = new Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center,
            new Mark(new Figure.Path([new Vector2(0f, (float)Fraction.Half), new Vector2(1f, (float)Fraction.Half)])) {
                Style = new(StyleRole.Line) { Rules = new([(StyleRole.Line, new ViewStyle { Strokes = Seq(guide) })]) },
            }.Grown())) { BoxSizing = marker };
        Look stack = new(StyleRole.Sheets) {
            Rules = new([(StyleRole.Sheets, ViewStyle.Unpainted with {
                Lengths = [(StyleLength.Gap, new Metric.Points(0f))],
            })]),
        };
        Option<Selection> selection = Chosen.Bind(static bound => bound.Value);
        Part.Choose choose = Chooser(projection) with { Toggles = selection.Exists(static held => held is Selection.Many) };
        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Vertical, projection.Sectioned(section => new Flex(PhysicalAxis.Vertical,
                section.Map((row, index) => member(Sheet(row, index, section.Count), row.Key))) { Style = stack }.Stretched(PhysicalAxis.Horizontal))
                + Addition.ToSeq()) { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } }) {
            Behavior = Transfers(choose),
        }.Grown());

        View Sheet(OutlineRow<(T Item, Item<T> Face)> row, int index, int count) {
            Item<T> face = row.Item.Face;
            Snapshot<T> held = Held([row.Item.Item]);
            bool open = selection.Map(current => current.Holds(row.Key)).IfNone(() => Opened(row.Key));
            bool near = Hover.Exists(key => key.Within(row.Key));
            View tile = Carded(row, index, BoxSizing.Content, new Look(StyleRole.Card) {
                States = open ? [StyleState.Chosen] : near ? [StyleState.Hovered] : [],
            });
            View projectedTile = projected.Drawn(tile, lift: near ? rise : 0f);
            View caption = new Flex(PhysicalAxis.Horizontal, new Layers {
                Style = new(face.Omitted ? StyleRole.Ring : StyleRole.Handle),
                BoxSizing = marker,
            }, new Flex(PhysicalAxis.Vertical, Seq(Captioned(held, face, new Text(face.Name) { Role = TypeRole.Label, MaxLines = 2 }))
                + face.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 2 }).ToSeq()) {
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal)) { Align = UnitPoint.Center, Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
            View header = callout.Map(side => new Flex(side.Axis, side.Map(
                near: Seq(caption, rail, projectedTile), far: Seq(projectedTile, rail, caption),
                top: Seq(caption, projectedTile), bottom: Seq(projectedTile, caption))) { Align = UnitPoint.Center, Gap = Gap.Inner }
                .Stretched(PhysicalAxis.Horizontal)).IfNone(projectedTile);
            bool stackedCaption = callout.Exists(static side => side.Axis == PhysicalAxis.Vertical);
            float extent = open || stackedCaption || index == count - 1 ? float.Max(footprint, pitch) : pitch;
            View shown = new Flex(PhysicalAxis.Vertical, header) {
                BoxSizing = new BoxSizing(Sizing.Fill, stackedCaption ? Sizing.Content : new Sizing.Fixed(new Metric.Points(extent))),
            };
            Seq<View> body = open ? Bodied(face, held, row.Key, Layout, Relaid, Pictures) + Removal(row).ToSeq() : [];
            return new Flex(PhysicalAxis.Vertical, shown.Cons(body)) {
                Style = new(StyleRole.ListRow) {
                    States = face.Omitted ? [StyleState.Muted] : [],
                    Rules = new([(StyleRole.ListRow, new ViewStyle {
                        Lengths = [(StyleLength.Inset, new Metric.Points(0f)), (StyleLength.Extent, new Metric.Points(0f))],
                    })]),
                },
                Behavior = tile.Behavior,
                Spoken = tile.Spoken with { Expanded = face.Body.IsEmpty ? None : Some(open) },
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
        }
    }

    private View Segmented(Projection projection, Func<OutlineRow<(T Item, Item<T> Face)>, Snapshot<T>, View> faced)
        => Chooser(projection).Drawn(member => new Flex(PhysicalAxis.Horizontal, projection.Rows.Map(row => member(faced(row, Held([row.Item.Item])) with {
            Behavior = Behavior.None with { Menu = Acting(row.Item.Face.Actions, row.Item.Item) },
        }, row.Key))));

    private View Tabbed(Projection projection)
        => Selectable.Match<View>(
            Some: chosen => new Tabs(projection.Keys, key => projection.ByKey.Find(key).Map(static entry => {
                Item<T> face = entry.Row.Item.Face;
                return new Item<Key>(face.Name) {
                    Icon = face.Icon, Section = face.Section, Note = face.Note, Picture = face.Picture, Progress = face.Progress, Pinned = face.Pinned, Terms = face.Terms,
                };
            }).IfNone(() => new Item<Key>(key.Identifier)), chosen.Focused(held => held.Lead || projection.Keys.Head,
                static (_, key) => new Selection.One(Some(key)))) {
                Enabled = _ => !Disabled,
                Order = Ordering,
                Ordered = Ordered,
                Removable = Removable,
                Hovered = Hovering(projection.Find),
                Activated = Activating(projection.Find),
                Content = Some<Func<Key, View>>(key => projection.ByKey.Find(key).Map(static entry => entry.Row.Item)
                    .Bind(row => Bodied(row.Face, Held([row.Item]), key, Layout, Relaid, Pictures).Head).IfNone(static () => new Layers())),
            },
            None: () => new Flex(PhysicalAxis.Horizontal, projection.Rows.Map<View>(static row => new Text(row.Item.Face.Name))));

    private Table<T> Tabulated(Context context) {
        Seq<T> items = Current.Filter(Holds).Strict();
        HashMap<Key, T> keyed = toHashMap(items.Map(item => (Identity(item), item)));
        Seq<Column<T>> columns = Group.Derived<T>().Bind(static group => group.Rows).Bind(Fields).Map(static field => new Column<T>(field));
        return new Table<T>(new Content<Seq<T>>.Ready(items), Identity, columns) {
            Chosen = Selectable,
            Hovered = Hovering(keyed.Find),
            Activated = Activating(keyed.Find),
            Actions = item => Acting(Face(item).In(context.Format.Culture).Actions, item),
            Find = Find,
            Children = Children,
            Open = Disabled ? Open.Map(static bound => bound with { Settable = false }) : Open,
            Numbered = Numbered,
            Follows = Follows,
            Moved = !Disabled && Ordered && Items.Settable ? Some(Reordered) : None,
            Edited = !Disabled && Items.Settable ? Some<Func<Key, Edit<T>, IO<Unit>>>((key, edit) => Applied([key], edit)) : None,
            Sized = Layout.Filter(_ => !Disabled).Map(layout => Form.Sized(Unfolding(new Key.Named(nameof(SessionLayout.Sized))), layout, Relaid)),
        };
    }

    private static Seq<Field<T>> Fields(Row<T> row)
        => row switch {
            Field<T> field => [field],
            Group<T> group => group.Rows.Bind(Fields),
            Command<T> or Display<T> => [],
        };

    // --- [CARDS]

    internal static View Card(Item<T> face, Snapshot<T> held, Seq<View> body, Option<Shortcut> shortcut,
        Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures, Option<View> caption, Option<Look> overlay = default, UnitPoint? alignment = null,
        Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default, Option<View> pictureOverride = default)
        => new Layers(
            (pictureOverride || face.Picture.Map(picture => LivePicture.Pictured(picture, pictures, footprint, policy)))
                .IfNone(() => new Layers { Style = new(StyleRole.Well) }).Grown(),
            new Flex(PhysicalAxis.Vertical,
                Seq<View>(new Flex(PhysicalAxis.Horizontal,
                    shortcut.Map(static key => (View)new Text(key.Spelled) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }).ToSeq()
                    + face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
                    + caption.ToSeq()
                    + Caption(face.Reading, TypeRole.Value)
                    + face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
                    + face.On.Map(on => Form.Control(on, held)).ToSeq()) { Align = UnitPoint.Leading })
                + face.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note }).ToSeq()
                + face.Value.Map(value => Form.Control(value, held)).ToSeq()
                + body
                + Actioned(face.Actions, held)) {
                Key = overlay.Map(static _ => s_caption),
                Style = overlay.IfNone(static () => new Look(StyleRole.OverlayCaption)),
                Align = alignment ?? UnitPoint.Bottom,
            }.Grown()) {
            Style = new(StyleRole.Card),
            Spoken = Accessible.Derived with { Label = face.Name, Help = face.Note, Shortcut = shortcut },
        };

    // --- [CHOICE]

    private Option<View> Addition
        => Added.Filter(_ => !Disabled).Map(add => (View)new Layers(new Layers { Style = new(StyleRole.Add) }) {
            Key = s_added,
            Style = new(StyleRole.ListRow),
            Behavior = Behavior.None with { Part = new Part.Press(_ => add) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        });

    private Option<View> Removal(OutlineRow<(T Item, Item<T> Face)> row)
        => !Disabled && Removable && Items.Settable && !row.Item.Face.Pinned
            ? Some(Form.Dismiss(Items.Edited(new Edit<Seq<T>>(EditPhase.Commit, items => items.Filter(item => Identity(item) != row.Key)))) with {
                Key = new Key.Named(nameof(Removal)).Under(row.Key),
            })
            : None;

    private Behavior Transfers(Part.Choose choose)
        => Behavior.None with {
            Lift = choose.Lifted.Map(static lift => new Lift(lift)),
            Drop = Disabled ? None : Dropped,
        };

    private Part.Choose Chooser(Projection projection)
        => new(projection.Keys, Selectable) {
            Order = Disabled ? None : Some(Ordering),
            Ordered = !Disabled && Ordered,
            Removable = !Disabled && Removable,
            Pinned = toHashSet(projection.Rows.Filter(static row => row.Item.Face.Pinned).Map(static row => row.Key)),
            Lifted = Disabled ? None : Lifted.Map<Func<Seq<Key>, IO<Transfer>>>(lift => {
                HashMap<Key, Seq<T>> chains = Chains(projection.Rows);
                return moving => IO.pure(lift(moving.Choose(chains.Find)));
            }),
            Viewed = Viewed,
            Hovered = Hovering(projection.Find),
            Activated = Activating(projection.Find),
        };

    private Option<Func<Option<Key>, IO<Unit>>> Hovering(Func<Key, Option<T>> find)
        => Hovered.Filter(_ => !Disabled).Map<Func<Option<Key>, IO<Unit>>>(hover => key => hover(key.Bind(find)));

    private Option<Func<Key, IO<Unit>>> Activating(Func<Key, Option<T>> find)
        => Activated.Filter(_ => !Disabled).Map<Func<Key, IO<Unit>>>(activate => key => IO.lift(find(key).ToFin(Fault.Of(PresentationReason.Missing, key))).Bind(activate));

    private Bound<Seq<Key>> Ordering
        => Items.Focused(items => Some(items.Map(Identity)),
            (items, keys) => {
                HashMap<Key, T> keyed = toHashMap(items.Map(item => (Identity(item), item)));
                return keys.Traverse(key => keyed.Find(key).ToFin(Fault.Of(PresentationReason.Missing, key))).As();
            }) with {
            Settable = !Disabled && Items.Settable && (Ordered || Removable),
        };

    private Fin<IO<Unit>> Reordered(Seq<Key> moving, Key target, Placement placement) {
        HashSet<Key> moved = toHashSet(moving);
        Seq<Key> rest = Current.Map(Identity).Filter(key => !moved.Contains(key)).Strict();
        return rest.Position(target)
            .Map(at => placement == Placement.After ? at + 1 : at)
            .Map(at => Ordering.Write(EditPhase.Commit, rest.Take(at) + moving + rest.Skip(at)))
            .ToFin(Fault.Of(PresentationReason.Missing, target));
    }

    // --- [ITEMS]

    private static HashMap<Key, Seq<T>> Chains(Seq<OutlineRow<(T Item, Item<T> Face)>> rows)
        => toHashMap(rows.Zip(rows.Scan(Seq<T>(), static (chain, row) => chain.Take(row.Depth).Add(row.Item.Item)).Tail, static (row, chain) => (row.Key, chain)));

    private Snapshot<T> Held(Seq<T> targets) => new(targets, (_, edit) => Applied(toHashSet(targets.Map(Identity)), edit)) { Format = Items.Format };

    private IO<Unit> Applied(HashSet<Key> keys, Edit<T> edit)
        => Items.Edited(new Edit<Seq<T>>(edit.Phase, items => items.Traverse(item => keys.Contains(Identity(item)) ? edit.Change(item) : item).As()));

    private bool Opened(Key key)
        => Arrangement is Arrangement.List { ExpandSelection: true }
            ? Chosen.Bind(static chosen => chosen.Value).Exists(selection => selection.Holds(key))
            : Open.Bind(static open => open.Value).Map(open => open.Contains(key)).IfNone(() => Layout.Exists(layout => layout.Unfolded.Contains(Unfolding(key))));

    private Option<IO<Unit>> Toggling(Key key)
        => Arrangement is Arrangement.List { ExpandSelection: true }
            ? Selectable.Filter(static chosen => chosen.Settable).Map(chosen => chosen.Edited(new Edit<Selection>(EditPhase.Commit,
                selection => selection.Pressed(Current.Map(Identity), key, KeyModifiers.Primary, clicked: true))))
            : Open.Map(open => !Disabled && open.Settable ? Some(open.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([key])))) : None)
                .IfNone(() => Layout.Filter(_ => !Disabled).Map(_ => Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([Unfolding(key)]) })));

    private Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);

    // --- [ACTIONS]

    private Seq<Command<Unit>> Acting(Seq<Command<T>> actions, T item)
        => Disabled || actions.IsEmpty ? [] : Strip<T>.Listed(actions, Held(Chosen.Bind(static chosen => chosen.Value)
            .Filter(chosen => Arrangement is not (Arrangement.Sheets or Arrangement.List { ExpandSelection: true }) && chosen.Holds(Identity(item)))
            .Map(chosen => Current.Filter(held => chosen.Holds(Identity(held)))).IfNone([item])));
}
