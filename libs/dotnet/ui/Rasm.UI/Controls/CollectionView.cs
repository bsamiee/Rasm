using System.Globalization;
using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Controls;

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
        public Option<ColorRamp> Scale { get; init; }
    }
}

internal sealed record CollectionProjection<T>(
    Seq<OutlineRow<(T Item, Item<T> Face)>> Rows,
    Seq<(Option<string> Section, Seq<OutlineRow<(T Item, Item<T> Face)>> Rows)> Sections,
    HashMap<Key, OutlineRow<(T Item, Item<T> Face)>> ByKey,
    Seq<Key> Keys) where T : notnull {
    internal static CollectionProjection<T> Build(
        Seq<T> source,
        Func<T, Item<T>> face,
        Func<T, Key> identity,
        Func<T, bool> holds,
        Search find,
        Option<Func<T, Seq<T>>> children,
        Func<Key, bool> opened,
        bool outline,
        CultureInfo culture) {
        (T Item, Item<T> Face) Paired(T item) => (item, face(item).In(culture));
        Seq<OutlineRow<(T Item, Item<T> Face)>> rows = OutlineRow<(T Item, Item<T> Face)>.Flatten(
            source.Filter(holds).Map(Paired),
            outline
                ? children.Map<Func<(T Item, Item<T> Face), Seq<(T Item, Item<T> Face)>>>(kids =>
                    held => kids(held.Item).Map(Paired)).IfNone(static () => static _ => [])
                : static _ => [],
            held => identity(held.Item),
            (_, key) => !find.Terms.IsEmpty || opened(key),
            find.Terms.IsEmpty ? None : Some<Func<(T Item, Item<T> Face), bool>>(held => find.Matches(held.Face, culture))).Strict();
        Seq<(Option<string> Section, Seq<OutlineRow<(T Item, Item<T> Face)>> Rows)> sections = toSeq(
            rows.GroupAdjacent(row => children.IsSome ? None : row.Item.Face.Section)
                .Select(static group => (Section: group.Key, Rows: toSeq(group).Strict()))).Strict();
        HashMap<Key, OutlineRow<(T Item, Item<T> Face)>> byKey = toHashMap(rows.Map(static row => (row.Key, row)));
        return new(rows, sections, byKey, rows.Map(static row => row.Key).Strict());
    }
}

public sealed record CollectionView<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component where T : notnull {

    // --- [STATE]

    private static readonly Key s_added = new Key.Named(nameof(Added));
    private static readonly Key s_caption = new Key.Named(nameof(StyleRole.OverlayCaption));
    private static readonly Key s_cancel = new Key.Named("Cancel");
    private static readonly StyleRole s_differenceLayer = new();
    private static readonly SKBlender s_differenceBlend = SKBlender.CreateBlendMode(SKBlendMode.Difference);
    private static readonly PlotPlane.Cartesian s_unitPlane = new(new Axis.Linear(AxisRange.Unit), new Axis.Linear(new AxisRange(1f, 0f)));
    private static readonly Grips<Fraction> s_wipeHorizontal = Grips.Fixed(
        Lens<Fraction, Vector2>.New(static at => new Vector2(at, 0.5f), static to => _ => Fraction.Clamped(to.X)));
    private static readonly Grips<Fraction> s_wipeVertical = Grips.Fixed(
        Lens<Fraction, Vector2>.New(static at => new Vector2(0.5f, at), static to => _ => Fraction.Clamped(to.Y)));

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

    // --- [DRAWING]

    public override View Drawn(Context context) {
        CollectionProjection<T> Projected() => CollectionProjection<T>.Build(
            Current, Face, Identity, Holds, Find, Children, Opened,
            outline: Arrangement is Arrangement.Outline, context.Format.Culture);
        View drawn = Arrangement switch {
            Arrangement.List list => Listed(Projected(), context, list),
            Arrangement.Form or Arrangement.Outline => Listed(Projected(), context, new Arrangement.List { Height = Sizing.Fill, ScrollChosenIntoView = true }),
            Arrangement.Frames frames => Frames(Projected(), context, frames),
            Arrangement.Sheets sheets => Sheets(Projected().Rows, Projected().Sections, context, sheets),
            Arrangement.Gallery gallery => Gallery(Projected(), context, gallery),
            Arrangement.Icons => Segmented(Projected().Rows, static (row, _) => row.Item.Face.Icon.Map(static icon => (View)new Glyph(icon)).IfNone(() => new Text(row.Item.Face.Name))),
            Arrangement.Line or Arrangement.Sentence => Segmented(Projected().Rows, (row, held) => Faced(context, row.Key, row.Item.Face, held, None).Stretched(PhysicalAxis.Horizontal)),
            Arrangement.Table => Tabulated(context),
            Arrangement.Tabs => Tabbed(context),
        };
        View marked = Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;
        return Disabled ? marked.WithState(StyleState.Disabled) : marked;
    }

    // --- [ROWS]

    private View Listed(CollectionProjection<T> projection, Context context, Arrangement.List list) {
        Part.Choose choose = Chooser(projection.Rows) with {
            Reveal = list.ScrollChosenIntoView,
            Toggles = list.ExpandSelection,
            Highlighted = toHashSet(Hover.ToSeq()),
        };
        Option<Key> anchor = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead);
        float baseRowExtent = list.RowHeight.Definite(context.Theme).IfNone(list.Thumbnail.Bind(thumb => thumb.Height.Definite(context.Theme)).IfNone(context.Theme.Control));
        float EstimateRow(Key key) => projection.ByKey.Find(key).Map(row => {
            float extra = Opened(row.Key) && !row.Item.Face.Body.IsEmpty ? row.Item.Face.Body.Count * context.Theme.Control * 2f : 0f;
            return baseRowExtent + extra;
        }).IfNone(baseRowExtent);

        bool canVirtualizeFlat = !list.Separators && !list.RowHeight.Stretches && Added.IsNone
            && projection.Sections.ForAll(static section => section.Section.IsNone);

        View scroll = canVirtualizeFlat
            ? new Scroll(PhysicalAxis.Vertical, choose.Listed(PhysicalAxis.Vertical, key =>
                projection.ByKey.Find(key).Map(row => (View)Element(context, row, Held([row.Item.Item]), list)).IfNone(static () => new Layers())) with {
                VariableExtent = true,
                Estimate = Some<Func<Key, float>>(EstimateRow),
                Anchor = anchor,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Behavior = Transfers(choose) with { Part = Disabled ? None : Some<Part>(choose) },
                Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.Tree : AccessRole.List },
            }) {
                KeepsEnd = Follows,
                BoxSizing = new BoxSizing(Sizing.Fill, list.Height),
                Style = new(StyleRole.Flex) { States = list.Compact ? [StyleState.Compact] : [] },
            }
            : choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
                new Flex(PhysicalAxis.Vertical, Sectioned(projection.Sections, section => list.Separators || list.RowHeight.Stretches
                    ? new Flex(PhysicalAxis.Vertical, section
                        .Map(row => Seq(member(Element(context, row, Held([row.Item.Item]), list), row.Key)))
                        .Intersperse(list.Separators ? Seq(Divider(PhysicalAxis.Vertical)) : [])
                        .Flatten()) {
                        Gap = Gap.Row,
                        BoxSizing = new BoxSizing(Sizing.Fill, list.RowHeight.Stretches ? new Sizing.Grow(Factor.Clamped(section.Count)) : Sizing.Content),
                    }
                    : new List(PhysicalAxis.Vertical, section.Map(static row => row.Key).Strict(), key =>
                        projection.ByKey.Find(key).Map(row => member(Element(context, row, Held([row.Item.Item]), list), row.Key)).IfNone(static () => new Layers())) {
                        VariableExtent = true,
                        Estimate = Some<Func<Key, float>>(EstimateRow),
                        Anchor = anchor,
                        BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                    }) + Addition.ToSeq()) { Gap = Gap.Row, BoxSizing = new BoxSizing(Sizing.Fill, list.RowHeight.Stretches ? Sizing.Fill : Sizing.Content) }) {
                KeepsEnd = Follows,
                BoxSizing = new BoxSizing(Sizing.Fill, list.Height),
                Style = new(StyleRole.Flex) { States = list.Compact ? [StyleState.Compact] : [] },
                Behavior = Transfers(choose),
                Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.Tree : AccessRole.List },
            });
        return list.Height is Sizing.Fixed ? scroll : Resized(scroll, projection.Rows.Count * context.Theme.Control);
    }

    private View Resized(View list, float full)
        => (from layout in Layout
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

    private Flex Element(Context context, OutlineRow<(T Item, Item<T> Face)> row, Snapshot<T> held, Arrangement.List list)
        => new(PhysicalAxis.Vertical,
            Seq<View>(new Flex(PhysicalAxis.Horizontal,
                (Children.IsSome, row.Item.Face.Body.IsEmpty) switch {
                    (true, _) => row.Indented(Toggling),
                    (false, false) => [DisclosureState.Of(Opened(row.Key)).Drawn(Toggling(row.Key), row.Key)],
                    (false, true) => [],
                }
                + Faced(context, row.Key, row.Item.Face, held, list.Thumbnail.Filter(_ => row.Item.Face.Picture.IsSome)).Cons(
                    (Children.IsSome ? row.Item.Face.Section.Map(static section => (View)new Text(section) { Role = TypeRole.Note }).ToSeq() : [])
                    + Children.Map(children => children(row.Item.Item).Count).Filter(static count => count > 0)
                        .Map(count => (View)new Text(count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }).ToSeq()
                    + (row.Item.Face.Presentation.IsSome || (list.Thumbnail.IsSome && row.Item.Face.Picture.IsSome) ? [] : Trailing(row.Key, row.Item.Face, held))
                    + Removal(row).ToSeq())) {
                Align = UnitPoint.Leading,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            })
            + (Opened(row.Key) ? Bodied(row.Item.Face, held, row.Key, Layout, Relaid, Pictures) : [])) {
            BoxSizing = new BoxSizing(Sizing.Fill, list.RowHeight) { Sticks = row.Disclosure.Expanded.Map(static _ => PhysicalAxis.Vertical) },
            Style = Look.None with { States = Marks(row.Item.Face) },
            Behavior = Behavior.None with { Menu = Acting(row.Item.Face.Actions, row.Item.Item) },
            Spoken = Accessible.Derived with {
                Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.ListItem,
                Label = row.Item.Face.Name,
                Expanded = row.Disclosure.Expanded,
                Collection = new AccessCollection { Level = Children.IsSome ? row.Depth + 1 : None },
            },
        };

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
                    + Noted(face.Note)
                    + Read(face.Reading)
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
                    new Flex(PhysicalAxis.Horizontal, caption.Stretched(PhysicalAxis.Horizontal).Cons(Read(face.Reading))) { Align = UnitPoint.Leading }
                        .Stretched(PhysicalAxis.Horizontal),
                    new Flex(PhysicalAxis.Horizontal, value.ToSeq() + Noted(face.Note)) { Align = UnitPoint.Leading }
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

    private static Seq<View> Noted(Option<string> note) => note.Map(static text => (View)new Text(text) { Role = TypeRole.Note, MaxLines = 1, Style = new(StyleRole.Caption) }).ToSeq();

    private static Seq<View> Read(Option<string> reading) => reading.Map(static text => (View)new Text(text) { Role = TypeRole.Value, MaxLines = 1, Style = new(StyleRole.Caption) }).ToSeq();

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
            Behavior = card.Behavior with { Menu = Disabled ? [] : Acting(face.Actions, row.Item.Item) },
        };
    }

    private View Gallery(CollectionProjection<T> projection, Context context, Arrangement.Gallery gallery) {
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
        SKSize tileEnvelope = gallery.Envelope(context.Theme, new SKSize(context.Width, rowExtent), rows.Count, hero: false);
        SKSize heroEnvelope = gallery.Envelope(context.Theme, new SKSize(context.Width, rowExtent), rows.Count, hero: true);
        Part.Choose choose = Chooser(rows);
        Option<Key> anchor = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead);

        bool canVirtualizeUniform = !gallery.FillOdd && Added.IsNone
            && projection.Sections.ForAll(static section => section.Section.IsNone);

        if (canVirtualizeUniform) {
            HashMap<Key, int> indexMap = toHashMap(rows.Map(static (row, index) => (row.Key, index)));
            return new Scroll(PhysicalAxis.Vertical, choose.Listed(PhysicalAxis.Vertical, key =>
                projection.ByKey.Find(key).Map(row => {
                    int idx = indexMap.Find(key).IfNone(0);
                    BoxSizing sizing = fitted.Map(fit => new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Points(fit.Height))))
                        .IfNone(() => gallery.RowHeight.Map(height => new BoxSizing(Sizing.Fill, new Sizing.Fixed(height(1))))
                            .IfNone(BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Clamped((float)Aspect) }));
                    OutlineRow<(T Item, Item<T> Face)> face = fitted.Exists(static fit => fit.Caption <= 0f) ? row with {
                        Item = (row.Item.Item,
                        row.Item.Face with { Name = "", Note = None, Value = None, On = None, Actions = [] })
                    } : row;
                    return Carded(face, idx, sizing, new Look(StyleRole.Card), footprint: Some(tileEnvelope), policy: Some(gallery.Footprint)) with {
                        Spoken = Accessible.Derived with { Label = row.Item.Face.Name },
                    };
                }).IfNone(static () => new Layers())) with {
                Across = Some(columns),
                Extent = Some<Metric>(new Metric.Points(float.Max(1f, rowExtent))),
                Anchor = anchor,
                Style = spacing,
                Align = UnitPoint.Center,
                Behavior = Transfers(choose) with { Part = Disabled ? None : Some<Part>(choose) },
            }) {
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
            };
        }

        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Vertical, Sectioned(projection.Sections, section => new Grid(columns, [section.Map((row, index) => {
                int span = gallery.FillOdd && count >= 2 && index is 0 && (int.IsOddInteger(section.Count) || !Find.Terms.IsEmpty) ? 2 : 1;
                BoxSizing sizing = fitted.Map(fit => new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Points(fit.Height))) { Span = new CellSpan(span, 1) })
                    .IfNone(() => gallery.RowHeight.Map(height => new BoxSizing(Sizing.Fill, new Sizing.Fixed(height(span))) { Span = new CellSpan(span, 1) })
                        .IfNone(BoxSizing.Content with { Width = Sizing.Fill, Span = new CellSpan(span, 1), Aspect = Factor.Clamped((float)Aspect * span) }));
                OutlineRow<(T Item, Item<T> Face)> face = fitted.Exists(static fit => fit.Caption <= 0f) ? row with { Item = (row.Item.Item,
                    row.Item.Face with { Name = "", Note = None, Value = None, On = None, Actions = [] }) } : row;
                return member(Carded(face, index, sizing, new Look(StyleRole.Card),
                    footprint: Some(span > 1 ? heroEnvelope : tileEnvelope), policy: Some(gallery.Footprint)) with {
                    Spoken = Accessible.Derived with { Label = row.Item.Face.Name },
                }, row.Key);
            })]) { Style = spacing, Align = UnitPoint.Center }.Stretched(PhysicalAxis.Horizontal)) + Addition.ToSeq()) {
                Gap = Gap.Group, Style = spacing, Align = UnitPoint.Center,
            }.Stretched(PhysicalAxis.Horizontal)) {
            Behavior = Transfers(choose),
        }.Grown());
    }

    // --- [FRAMES]

    private View Frames(CollectionProjection<T> projection, Context context, Arrangement.Frames frames) {
        SolvedTheme theme = context.Theme;
        Seq<(OutlineRow<(T Item, Item<T> Face)> Row, float Weight)> weighted = projection.Rows
            .Map(row => (Row: row, Weight: Weight.Map(weight => float.Max(0f, weight(row.Item.Item))).IfNone(1f)))
            .Filter(static item => item.Weight > 0f && float.IsFinite(item.Weight)).Strict();
        Seq<OutlineRow<(T Item, Item<T> Face)>> shown = weighted.Map(static item => item.Row).Strict();
        Part.Choose choose = Chooser(shown);
        Behavior transfers = Transfers(choose);

        return frames.Compact.Match(
            Some: compact => context.Width < theme.Points(compact.BelowWidth)
                ? Compose(compact.Compact)
                : new Fitted(Compose(frames) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = new Limits(compact.BelowHeight, None) }) },
                    Compose(compact.Compact)) { Along = PhysicalAxis.Vertical },
            None: () => Compose(frames));

        View Compose(Arrangement.Frames film)
            => Composition switch {
                FrameComposition.Slices slices when !shown.IsEmpty => RegisteredSlices(film, slices, shown, choose, transfers, context),
                FrameComposition.Wipe wipe when shown.Count >= 2 => RegisteredWipe(film, wipe, shown[0], shown[1], context),
                FrameComposition.Difference diff when shown.Count >= 2 => RegisteredDifference(film, diff, shown[0], shown[1], context),
                _ => Filmstrip(film, weighted, shown, choose, transfers, context),
            };
    }

    private TrackPartition SamplePartition(TrackPartition target, SolvedTheme theme)
        => theme.Motion == MotionLevel.None
            ? target
            : (from motion in Motion
               where motion.Value.Count == target.Count
               let sample = motion.Sample(Clock.IfNone(NodaTime.Duration.Zero))
               select sample.Value).IfNone(target);

    private View Filmstrip(
        Arrangement.Frames film,
        Seq<(OutlineRow<(T Item, Item<T> Face)> Row, float Weight)> weighted,
        Seq<OutlineRow<(T Item, Item<T> Face)>> shown,
        Part.Choose choose,
        Behavior transfers,
        Context context) {
        SolvedTheme theme = context.Theme;
        float available = float.Max(0f, BoxSizing.Width.Based(context.Width, context.Width, theme));
        float height = float.Max(1f, film.Height.Based(theme.Control, available, theme));
        float rest = float.Max(1f, film.Rest.Based(height, available, theme));
        float least = float.Max(1f, film.Rest.Limits.Solved(theme).Least);
        Option<Key> lead = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead).Filter(key => choose.Keys.Position(key).IsSome);
        Option<int> over = Disabled ? None : Hover.Bind(key => choose.Keys.Position(key));
        float selected = film.Chosen.Map(theme.Points).IfNone(float.Max(rest, height * (float)Aspect));
        float hoverDelta = film.Hovered.Map(theme.Points).IfNone(float.Max(0f, (selected - rest) * (float)Fraction.Half));
        float gap = film.Spacing.Map(theme.Points).IfNone(() => theme.Points(Gap.Cell));
        bool preserve = film.PreserveWidths && Weight.IsNone;
        bool dense = Weight.IsNone && !preserve && least < rest && shown.Count * rest
            + (lead.IsSome ? float.Max(0f, selected - rest) : 0f) + gap * int.Max(0, shown.Count - 1) > available;
        float spacing = dense ? film.DenseGap.Map(theme.Points).IfNone(gap) : gap;
        float addReserve = Added.IsSome ? height + spacing : 0f;
        float room = float.Max(0f, available - spacing * int.Max(0, shown.Count - 1) - addReserve);
        double totalWeight = weighted.Sum(static item => (double)item.Weight);
        int? hovered = over.ToNullable();
        float baseWidth = float.Clamp((room - (lead.IsSome ? selected : 0f)) / int.Max(1, shown.Count - (lead.IsSome ? 1 : 0)), least, float.Max(rest, least));

        // Hero keeps its width when a neighbor is hovered — zero hover CSS width transfer
        Seq<Option<float>> fixedWidths = weighted.Map((item, index) => (Weight.IsSome, lead == Some(item.Row.Key), dense, hovered) switch {
            (true, _, _, _) => Some(totalWeight > 0d ? (float)(room * (item.Weight / totalWeight)) : rest),
            (false, true, _, _) => Some(selected),
            (false, false, false, int at) when at == index => Some(rest + float.Max(0f, hoverDelta)),
            (false, false, false, _) => Some(rest),
            (false, false, true, int at) when at == index => Some(float.Max(baseWidth, film.Magnified.Map(theme.Points).IfNone(rest))),
            (false, false, true, int at) => film.Neighbours.At(int.Abs(index - at) - 1).Map(metric => float.Max(baseWidth, theme.Points(metric))),
            (false, false, true, null) => None,
        }).Strict();

        (int elastic, float fixedTotal) = fixedWidths.Fold((Elastic: 0, Fixed: 0f), static (totals, width) =>
            (totals.Elastic + (width.IsNone ? 1 : 0), totals.Fixed + width.IfNone(0f)));
        float normal = elastic is 0 ? rest : float.Clamp((room - fixedTotal) / elastic, least, float.Max(rest, least));
        float excess = fixedTotal - (shown.Count - elastic) * least;
        float reduction = dense && excess > 0f ? float.Clamp((room - shown.Count * least) / excess, 0f, 1f) : 1f;
        float Reduced(float width) => float.Lerp(least, float.Max(least, width), reduction);

        Seq<float> targetWidths = fixedWidths.Map(width => float.Max(least, dense ? width.Map(Reduced).IfNone(normal) : width.IfNone(normal))).Strict();
        float totalTargetWidth = targetWidths.Sum();
        TrackPartition targetPartition = TrackPartition.FromWidths(targetWidths);
        TrackPartition sampled = SamplePartition(targetPartition, theme);
        Seq<float> widths = totalTargetWidth > 0f && sampled.Count == shown.Count
            ? sampled.PixelSpans(0f, totalTargetWidth).Map(span => float.Max(1f, (span.End - span.Start) * totalTargetWidth)).Strict()
            : targetWidths;

        SKSize envelope = film.Envelope(theme, new SKSize(available, height), shown.Count, film.Footprint.Overshoot);
        StyleSheet band = new([(StyleRole.Flex, ViewStyle.Unpainted with {
            Lengths = preserve
                ? [(StyleLength.Gap, new Metric.Points(spacing)), (StyleLength.Inset, new Metric.Points(0f))]
                : [(StyleLength.Gap, new Metric.Points(spacing))],
        })]);

        Option<View> track = TrackFor(shown, widths, spacing);

        View Tile(OutlineRow<(T Item, Item<T> Face)> row, int index, float width) {
            bool active = lead == Some(row.Key);
            bool caption = film.CaptionMin.ForAll(minimum => (preserve ? width >= theme.Points(minimum) : width > theme.Points(minimum))
                && (active || index == hovered || Weight.IsSome));
            Option<Look> overlay = film.CaptionMin.Map(_ => new Look(StyleRole.OverlayCaption) {
                Opacity = caption ? Fraction.MaxValue : Fraction.MinValue,
                Rules = theme.Motion == MotionLevel.None
                    ? StyleSheet.Empty
                    : new([(StyleRole.OverlayCaption, new ViewStyle { Transition = theme.Timing.Fade })]),
            });
            ViewStyle shape = new() {
                Within = caption ? [] : [(StyleRole.OverlayCaption, new ViewStyle { Opacity = Fraction.MinValue })],
                Lengths = [(StyleLength.Inset, new Metric.Points(0f))],
            };
            Look style = new(StyleRole.Card) {
                Rules = new([(StyleRole.Card, shape)]),
                States = Marks(row.Item.Face).Union(Disabled ? [StyleState.Disabled] : []),
            };
            BoxSizing sizing = new(new Sizing.Fixed(new Metric.Points(width)), new Sizing.Fixed(new Metric.Points(height)));
            return Carded(row, index, sizing, style, film, overlay, Some(envelope), Some(film.Footprint));
        }

        Seq<View> addition = Disabled ? [] : Addition.Map(add => preserve ? add with {
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(height)), new Sizing.Fixed(new Metric.Points(height))),
        } : add).ToSeq();
        float totalStripWidth = Layouts.Summed(widths + addition.Map(_ => height), spacing);
        Sizing contentWidth = new Sizing.Fixed(new Metric.Points(float.Max(0f, totalStripWidth)));

        return choose.Drawn(member => {
            View cards = new Flex(PhysicalAxis.Horizontal, shown.Zip(widths).Map((pair, index) =>
                member(Tile(pair.First, index, pair.Second), pair.First.Key)) + addition) {
                BoxSizing = new BoxSizing(contentWidth, Sizing.Content),
                Style = new(StyleRole.Flex) { Rules = band },
            };
            return FrameSurface(cards, track, film.Height, transfers, context);
        });
    }

    private View RegisteredSlices(
        Arrangement.Frames film,
        FrameComposition.Slices slices,
        Seq<OutlineRow<(T Item, Item<T> Face)>> shown,
        Part.Choose choose,
        Behavior transfers,
        Context context) {
        SolvedTheme theme = context.Theme;
        float available = float.Max(1f, BoxSizing.Width.Based(context.Width, context.Width, theme));
        float height = float.Max(1f, film.Height.Based(theme.Control * 4f, available, theme));
        float spacing = film.Spacing.Map(theme.Points).IfNone(1f);
        float room = float.Max(1f, available - spacing * int.Max(0, shown.Count - 1));
        Option<int> over = Disabled ? None : Hover.Bind(key => choose.Keys.Position(key));
        Option<Key> lead = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead).Filter(key => choose.Keys.Position(key).IsSome);

        // Registered slices begin evenly, enlarge ONLY hovered candidate, distribute remainder evenly
        float maxHoverShare = shown.Count <= 1
            ? 1f
            : float.Clamp((float)slices.HoveredShare, 1f / shown.Count, 1f - (shown.Count - 1) * float.Min(0.08f, 0.5f / shown.Count));
        TrackPartition target = over.Match(
            Some: hoveredIndex => TrackPartition.Focused(shown.Count, hoveredIndex, Fraction.Clamped(maxHoverShare)),
            None: () => TrackPartition.Equal(shown.Count));
        TrackPartition sampled = SamplePartition(target, theme);
        Seq<(float Start, float End)> normSpans = sampled.PixelSpans(0f, room).Strict();
        Seq<float> widths = normSpans.Map(span => float.Max(1f, (span.End - span.Start) * room)).Strict();
        SKSize fullFootprint = slices.SourceSize.IfNone(new SKSize(room, height));

        StyleSheet band = new([(StyleRole.Flex, ViewStyle.Unpainted with {
            Lengths = [(StyleLength.Gap, new Metric.Points(spacing)), (StyleLength.Inset, new Metric.Points(0f))],
        })]);

        Option<View> track = TrackFor(shown, widths, spacing);

        View SliceTile(OutlineRow<(T Item, Item<T> Face)> row, int index, (float Start, float End) norm, float width) {
            bool active = lead == Some(row.Key);
            bool hovered = over == Some(index);
            bool caption = film.CaptionMin.ForAll(minimum => width >= theme.Points(minimum));
            Option<Look> overlay = film.CaptionMin.Map(_ => new Look(StyleRole.OverlayCaption) {
                Opacity = caption ? Fraction.MaxValue : Fraction.MinValue,
                Rules = theme.Motion == MotionLevel.None
                    ? StyleSheet.Empty
                    : new([(StyleRole.OverlayCaption, new ViewStyle { Transition = theme.Timing.Fade })]),
            });
            View cropped = RegisteredSliceView(row.Item.Item, row.Item.Face, norm, fullFootprint, film.Footprint, PhysicalAxis.Horizontal);
            Look style = new(StyleRole.Card) {
                Rules = new([(StyleRole.Card, new ViewStyle {
                    Within = caption ? [] : [(StyleRole.OverlayCaption, new ViewStyle { Opacity = Fraction.MinValue })],
                    Lengths = [(StyleLength.Inset, new Metric.Points(0f))],
                })]),
                States = Marks(row.Item.Face)
                    .Union(active ? [StyleState.Chosen] : [])
                    .Union(hovered ? [StyleState.Hovered] : [])
                    .Union(Disabled ? [StyleState.Disabled] : []),
            };
            BoxSizing sizing = new(new Sizing.Fixed(new Metric.Points(width)), new Sizing.Fixed(new Metric.Points(height)));
            return Carded(row, index, sizing, style, film, overlay, Some(fullFootprint), Some(film.Footprint), Some(cropped));
        }

        return choose.Drawn(member => {
            View strip = new Flex(PhysicalAxis.Horizontal, shown.Zip(normSpans.Zip(widths)).Map((pair, index) =>
                member(SliceTile(pair.First, index, pair.Second.First, pair.Second.Second), pair.First.Key))) {
                BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(available)), new Sizing.Fixed(new Metric.Points(height))),
                Style = new(StyleRole.Flex) { Rules = band },
            };
            return FrameSurface(strip, track, film.Height, transfers, context);
        });
    }

    private View RegisteredWipe(
        Arrangement.Frames film,
        FrameComposition.Wipe wipe,
        OutlineRow<(T Item, Item<T> Face)> before,
        OutlineRow<(T Item, Item<T> Face)> after,
        Context context) {
        SolvedTheme theme = context.Theme;
        float available = float.Max(1f, BoxSizing.Width.Based(context.Width, context.Width, theme));
        float height = float.Max(1f, film.Height.Based(theme.Control * 6f, available, theme));
        SKSize fullFootprint = new(available, height);
        Fraction rawPos = wipe.Position.Value.IfNone(Fraction.Half);
        TrackPartition target = TrackPartition.FromEdges([0f, (float)rawPos, 1f]);
        TrackPartition sampled = SamplePartition(target, theme);
        float split = sampled.Edges.At(1).IfNone((float)rawPos);

        View firstLayer = RegisteredSliceView(before.Item.Item, before.Item.Face, (0f, split), fullFootprint, film.Footprint, wipe.Along);
        View secondLayer = RegisteredSliceView(after.Item.Item, after.Item.Face, (split, 1f), fullFootprint, film.Footprint, wipe.Along);
        View curtain = new Flex(wipe.Along,
            firstLayer with {
                Key = before.Key,
                BoxSizing = new BoxSizing(
                    wipe.Along == PhysicalAxis.Horizontal ? new Sizing.Fixed(new Metric.Points(available * split)) : Sizing.Fill,
                    wipe.Along == PhysicalAxis.Vertical ? new Sizing.Fixed(new Metric.Points(height * split)) : Sizing.Fill),
            },
            secondLayer with {
                Key = after.Key,
                BoxSizing = new BoxSizing(
                    wipe.Along == PhysicalAxis.Horizontal ? new Sizing.Fixed(new Metric.Points(available * (1f - split))) : Sizing.Fill,
                    wipe.Along == PhysicalAxis.Vertical ? new Sizing.Fixed(new Metric.Points(height * (1f - split))) : Sizing.Fill),
            }) {
            Style = new(StyleRole.Flex) {
                Rules = new([(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, new Metric.Points(0f))] })]),
            },
        }.Grown();

        View needle = new Mark(new Figure.Path(wipe.Along == PhysicalAxis.Horizontal
            ? [new Vector2(split, 0f), new Vector2(split, 1f)]
            : [new Vector2(0f, split), new Vector2(1f, split)])) {
            Style = new(StyleRole.Needle),
        };
        Bound<Fraction> gripBound = Disabled ? wipe.Position with { Settable = false } : wipe.Position;
        View divider = new Part.Drag<Fraction>(gripBound, wipe.Along == PhysicalAxis.Horizontal ? s_wipeHorizontal : s_wipeVertical) {
            Ground = CursorShape.Resizing(wipe.Along),
        }.Drawn(s_unitPlane, needle).Grown();

        View captions = new Flex(PhysicalAxis.Horizontal,
            new Text(before.Item.Face.Name) { Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.OverlayCaption) },
            new Layers().Stretched(PhysicalAxis.Horizontal),
            new Text(after.Item.Face.Name) { Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.OverlayCaption) }) {
            Align = UnitPoint.Bottom,
        }.Grown();

        View stage = new Layers(curtain, divider, captions) {
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(available)), new Sizing.Fixed(new Metric.Points(height))),
            Style = new(StyleRole.Card) { States = Disabled ? [StyleState.Disabled] : [] },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = $"{before.Item.Face.Name} / {after.Item.Face.Name}",
            },
        };
        Option<View> track = TrackFor([before, after], [available * split, available * (1f - split)], 0f);
        return FrameSurface(stage, track, film.Height, Behavior.None, context);
    }

    private View RegisteredDifference(
        Arrangement.Frames film,
        FrameComposition.Difference diff,
        OutlineRow<(T Item, Item<T> Face)> before,
        OutlineRow<(T Item, Item<T> Face)> after,
        Context context) {
        SolvedTheme theme = context.Theme;
        float available = float.Max(1f, BoxSizing.Width.Based(context.Width, context.Width, theme));
        float height = float.Max(1f, film.Height.Based(theme.Control * 6f, available, theme));
        SKSize fullFootprint = new(available, height);
        View baseImage = RegisteredSliceView(before.Item.Item, before.Item.Face, (0f, 1f), fullFootprint, film.Footprint, PhysicalAxis.Horizontal);
        View overlayImage = RegisteredSliceView(after.Item.Item, after.Item.Face, (0f, 1f), fullFootprint, film.Footprint, PhysicalAxis.Horizontal, diff.Scale);
        View blended = new Layers(overlayImage) {
            Style = new(s_differenceLayer) {
                Rules = new([(s_differenceLayer, ViewStyle.Unpainted with { Blend = s_differenceBlend })]),
            },
        }.Grown();
        View caption = new Flex(PhysicalAxis.Horizontal,
            new Text($"{before.Item.Face.Name} \u2212 {after.Item.Face.Name}") { Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.OverlayCaption) }) {
            Align = UnitPoint.BottomLeading,
        }.Grown();
        View stage = new Layers(baseImage, blended, caption) {
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(available)), new Sizing.Fixed(new Metric.Points(height))),
            Style = new(StyleRole.Card) { States = Disabled ? [StyleState.Disabled] : [] },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Image,
                Label = $"{before.Item.Face.Name} - {after.Item.Face.Name}",
            },
        };
        Option<View> track = TrackFor([before, after], [available * 0.5f, available * 0.5f], 0f);
        return FrameSurface(stage, track, film.Height, Behavior.None, context);
    }

    private View RegisteredSliceView(T item, Item<T> face, (float Start, float End) norm, SKSize fullFootprint, FootprintPolicy policy,
        PhysicalAxis along, Option<ColorRamp> scale = default) {
        float lo = float.Clamp(norm.Start, 0f, 1f);
        float hi = float.Clamp(norm.End, lo, 1f);
        if (hi - lo <= 1e-5f) return new Layers { Style = new(StyleRole.Well) }.Grown();
        Option<SKRect> explicitBounds = RegisteredBounds.Map(read => read(item));
        return face.Picture.Match<View>(
            Some: picture => picture switch {
                ItemPicture.Still still => new Image(still.Source) {
                    Rules = new ImageRules {
                        Fit = ImageFit.Cover,
                        Scale = scale,
                        Footprint = Some(fullFootprint),
                        FootprintPolicy = policy,
                        Source = Some(CropRect(explicitBounds.IfNone(still.Source.Info.Rect), lo, hi, along)),
                    },
                }.Grown(),
                _ => SlicePlot(LivePicture.Pictured(picture, Pictures, Some(fullFootprint), Some(policy)), lo, hi, along),
            },
            None: static () => new Layers { Style = new(StyleRole.Well) }.Grown());
    }

    private static View SlicePlot(View fullFramePicture, float lo, float hi, PhysicalAxis along)
        => AxisRange.Validated(lo, hi).ToOption().Match<View>(
            Some: slice => new Plotted(
                along == PhysicalAxis.Horizontal
                    ? new PlotPlane.Cartesian(new Axis.Linear(slice), new Axis.Linear(new AxisRange(1f, 0f)))
                    : new PlotPlane.Cartesian(new Axis.Linear(AxisRange.Unit), new Axis.Linear(new AxisRange(hi, lo))),
                new Pinned(Vector2.Zero, fullFramePicture.Grown()) { Span = Vector2.One }).Grown(),
            None: () => fullFramePicture.Grown());

    private static SKRect CropRect(SKRect bounds, float lo, float hi, PhysicalAxis along)
        => along == PhysicalAxis.Horizontal
            ? new SKRect(float.Lerp(bounds.Left, bounds.Right, lo), bounds.Top, float.Lerp(bounds.Left, bounds.Right, hi), bounds.Bottom)
            : new SKRect(bounds.Left, float.Lerp(bounds.Top, bounds.Bottom, lo), bounds.Right, float.Lerp(bounds.Top, bounds.Bottom, hi));

    private Option<View> TrackFor(Seq<OutlineRow<(T Item, Item<T> Face)>> shown, Seq<float> widths, float spacing)
        => Track.Filter(_ => !shown.IsEmpty && widths.Count == shown.Count).Map<View>(draw => {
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
        return Cancelled.Filter(_ => !Disabled).Match<View>(
            Some: cancel => new Flex(PhysicalAxis.Horizontal,
                scrolled with { BoxSizing = scrolled.BoxSizing with { Width = Sizing.Fill } },
                Form.Dismiss(cancel) with {
                    Key = s_cancel,
                    Spoken = Accessible.Derived with {
                        Role = AccessRole.Button,
                        Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, "Cancel"),
                        Shortcut = new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None },
                    },
                }) {
                Align = UnitPoint.Center,
                BoxSizing = new BoxSizing(Sizing.Fill, track.IsSome ? Sizing.Content : height),
            },
            None: () => scrolled);
    }

    private View Sheets(
        Seq<OutlineRow<(T Item, Item<T> Face)>> rows,
        Seq<(Option<string> Section, Seq<OutlineRow<(T Item, Item<T> Face)>> Rows)> sections,
        Context context,
        Arrangement.Sheets sheets) {
        SolvedTheme theme = context.Theme;
        float rail = theme.Points(Gap.Cell);
        float labelRoom = 7f * theme.Control;
        Option<Side> callout = sheets.Callout.Map(side => side.Axis == PhysicalAxis.Horizontal && context.Width < labelRoom * 2f + rail
            ? Side.Bottom : side);
        bool beside = callout.Exists(static side => side.Axis == PhysicalAxis.Horizontal);
        float offered = callout == sheets.Callout ? context.Width * (float)sheets.WidthShare : context.Width;
        float width = float.Min(theme.Points(sheets.Width), beside ? float.Min(offered, context.Width - labelRoom - rail) : offered);
        return ProjectedCard.Fit(sheets.Aspect, sheets.Tilt, new SKSize(width, float.PositiveInfinity))
            .Map(projected => DrawSheets(rows, sections, theme, sheets, projected, callout))
            .IfNone(() => Listed(new CollectionProjection<T>(rows, sections, toHashMap(rows.Map(static row => (row.Key, row))), rows.Map(static row => row.Key)), context, new Arrangement.List()));
    }

    private View DrawSheets(
        Seq<OutlineRow<(T Item, Item<T> Face)>> rows,
        Seq<(Option<string> Section, Seq<OutlineRow<(T Item, Item<T> Face)>> Rows)> sections,
        SolvedTheme theme,
        Arrangement.Sheets sheets,
        ProjectedCard projected,
        Option<Side> callout) {
        float footprint = projected.Size.Height;
        float pitch = sheets.Pitch.Clamped(footprint, theme);
        float rise = sheets.Rise.Map(theme.Points).IfNone(0f);
        float beat = theme.Points(Gap.Row);
        Metric dot = new Metric.Points(theme.Points(Gap.Cell));
        Stroke guide = new(new ColorValue.Ink(Ink.Soft)) {
            Patterns = PathEffect.Dash.Validated([beat, beat]).ToOption().Map(static dash => Seq<PathEffect>(dash)).ToSeq(),
        };
        View rail = new Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center,
            new Mark(new Figure.Path([new Vector2(0f, (float)Fraction.Half), new Vector2(1f, (float)Fraction.Half)])) {
                Style = new(StyleRole.Line) { Rules = new([(StyleRole.Line, new ViewStyle { Strokes = Seq(guide) })]) },
            }.Grown())) { BoxSizing = new BoxSizing(new Sizing.Fixed(dot), new Sizing.Fixed(dot)) };
        Look stack = new(StyleRole.Sheets) {
            Rules = new([(StyleRole.Sheets, ViewStyle.Unpainted with {
                Lengths = [(StyleLength.Gap, new Metric.Points(0f))],
            })]),
        };
        Part.Choose choose = Chooser(rows) with { Toggles = Chosen.Bind(static bound => bound.Value).Exists(static selection => selection is Selection.Many) };
        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Vertical, Sectioned(sections, section => new Flex(PhysicalAxis.Vertical,
                section.Map((row, index) => member(Sheet(row, index, section.Count), row.Key))) { Style = stack }.Stretched(PhysicalAxis.Horizontal))
                + Addition.ToSeq()) { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } }) {
            Behavior = Transfers(choose),
        }.Grown());

        View Sheet(OutlineRow<(T Item, Item<T> Face)> row, int index, int count) {
            Item<T> face = row.Item.Face;
            Snapshot<T> held = Held([row.Item.Item]);
            bool open = Chosen.Bind(static chosen => chosen.Value).Map(current => current.Holds(row.Key)).IfNone(() => Opened(row.Key));
            bool near = Hover.Exists(key => key.Within(row.Key));
            View tile = Carded(row, index, BoxSizing.Content, new Look(StyleRole.Card) {
                States = open ? [StyleState.Chosen] : near ? [StyleState.Hovered] : [],
            });
            View projectedTile = projected.Drawn(tile, lift: near ? rise : 0f);
            View caption = new Flex(PhysicalAxis.Horizontal, new Layers {
                Style = new(face.Omitted ? StyleRole.Ring : StyleRole.Handle),
                BoxSizing = new BoxSizing(new Sizing.Fixed(dot), new Sizing.Fixed(dot)),
            }, new Flex(PhysicalAxis.Vertical, Seq(Captioned(held, face, new Text(face.Name) { Role = TypeRole.Label, MaxLines = 2 }))
                + face.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 2 }).ToSeq()) {
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal)) { Align = UnitPoint.Center, Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
            View header = callout.Map<View>(side => new Flex(side.Axis, side.Map(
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

    private View Segmented(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Func<OutlineRow<(T Item, Item<T> Face)>, Snapshot<T>, View> faced)
        => Chooser(rows).Drawn(member => new Flex(PhysicalAxis.Horizontal, rows.Map(row => member(faced(row, Held([row.Item.Item])) with {
            Behavior = Behavior.None with { Menu = Disabled ? [] : Acting(row.Item.Face.Actions, row.Item.Item) },
        }, row.Key))));

    private View Tabbed(Context context) {
        Seq<(Key Key, (T Item, Item<T> Face) Row)> items = Current.Filter(Holds)
            .Map(item => (Identity(item), (item, Face(item).In(context.Format.Culture)))).Strict();
        Seq<Key> keys = items.Map(static item => item.Key).Strict();
        HashMap<Key, (T Item, Item<T> Face)> keyed = toHashMap(items);
        return Chosen.Match<View>(
            Some: chosen => new Tabs(keys, key => keyed.Find(key).Map(static row => new Item<Key>(row.Face.Name) {
                Icon = row.Face.Icon, Note = row.Face.Note, Picture = row.Face.Picture, Progress = row.Face.Progress,
                Pinned = row.Face.Pinned, Terms = row.Face.Terms,
            }).IfNone(() => new Item<Key>(key.Identifier)), chosen.Focused(held => held.Lead || keys.Head,
                static (_, key) => new Selection.One(Some(key)))) {
                Order = Ordering,
                Ordered = Ordered,
                Removable = Removable,
                Hovered = Hovering(key => keyed.Find(key).Map(static row => row.Item)),
                Activated = Activating(key => keyed.Find(key).Map(static row => row.Item)),
                Content = Some<Func<Key, View>>(key => keyed.Find(key).Bind(row => Bodied(row.Face, Held([row.Item]), key, Layout, Relaid, Pictures).Head)
                    .IfNone(static () => new Layers())),
            },
            None: () => new Flex(PhysicalAxis.Horizontal, items.Map(static item => (View)new Text(item.Row.Face.Name))));
    }

    private Table<T> Tabulated(Context context) {
        Seq<T> items = Current.Filter(Holds).Strict();
        HashMap<Key, T> keyed = toHashMap(items.Map(item => (Identity(item), item)));
        Seq<Column<T>> columns = Group.Derived<T>().Bind(static group => group.Rows).Bind(Fields).Map(static field => new Column<T>(field));
        return new Table<T>(new Content<Seq<T>>.Ready(items), Identity, columns) {
            Chosen = Chosen,
            Hovered = Hovering(keyed.Find),
            Activated = Activating(keyed.Find),
            Actions = item => Acting(Face(item).In(context.Format.Culture).Actions, item),
            Find = Find,
            Children = Children,
            Open = Open,
            Numbered = Numbered,
            Follows = Follows,
            Moved = Ordered && Items.Settable ? Some(Reordered) : None,
            Edited = Items.Settable ? Some<Func<Key, Edit<T>, IO<Unit>>>((key, edit) => Applied([key], edit)) : None,
            Sized = Layout.Map(layout => Form.Sized(Unfolding(new Key.Named(nameof(SessionLayout.Sized))), layout, Relaid)),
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
                    + Read(face.Reading)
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
                Key = new Key.Named("Remove").Under(row.Key),
            })
            : None;

    private static Seq<View> Sectioned(Seq<(Option<string> Section, Seq<OutlineRow<(T Item, Item<T> Face)>> Rows)> sections,
        Func<Seq<OutlineRow<(T Item, Item<T> Face)>>, View> drawSection)
        => sections.Bind(group =>
            group.Section.Map(static name => (View)new Text(name) {
                Key = new Key.Named($"Section:{name}"),
                Role = TypeRole.Label,
                Style = new(StyleRole.Header),
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
                Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }).ToSeq().Add(drawSection(group.Rows)));

    private Behavior Transfers(Part.Choose choose)
        => Behavior.None with {
            Lift = Disabled ? None : choose.Lifted.Map(static lift => new Lift(lift)),
            Drop = Disabled ? None : Dropped,
        };

    private Part.Choose Chooser(Seq<OutlineRow<(T Item, Item<T> Face)>> rows) {
        HashMap<Key, T> keyed = toHashMap(rows.Map(static row => (row.Key, row.Item.Item)));
        Option<Bound<Selection>> chosen = Disabled
            ? Chosen.Map(static bound => bound with { Settable = false })
            : Chosen;
        return new Part.Choose(rows.Map(static row => row.Key).Strict(), chosen) {
            Order = Disabled ? None : Some(Ordering),
            Ordered = !Disabled && Ordered,
            Removable = !Disabled && Removable,
            Pinned = toHashSet(rows.Filter(static row => row.Item.Face.Pinned).Map(static row => row.Key)),
            Lifted = Disabled ? None : Lifted.Map<Func<Seq<Key>, IO<Transfer>>>(lift => {
                HashMap<Key, Seq<T>> chains = Chains(rows);
                return moving => IO.pure(lift(moving.Choose(chains.Find)));
            }),
            Viewed = Viewed,
            Hovered = Disabled ? None : Hovering(keyed.Find),
            Activated = Disabled ? None : Activating(keyed.Find),
        };
    }

    private Option<Func<Option<Key>, IO<Unit>>> Hovering(Func<Key, Option<T>> find) => Hovered.Map<Func<Option<Key>, IO<Unit>>>(hover => key => hover(key.Bind(find)));

    private Option<Func<Key, IO<Unit>>> Activating(Func<Key, Option<T>> find)
        => Activated.Map<Func<Key, IO<Unit>>>(activate => key => IO.lift(find(key).ToFin(Fault.Of(UIReason.Missing, key))).Bind(activate));

    private Bound<Seq<Key>> Ordering
        => Items.Focused(items => Some(items.Map(Identity)),
            (items, keys) => {
                HashMap<Key, T> keyed = toHashMap(items.Map(item => (Identity(item), item)));
                return keys.Traverse(key => keyed.Find(key).ToFin(Fault.Of(UIReason.Missing, key))).As();
            }) with {
            Settable = Items.Settable && (Ordered || Removable),
        };

    private Fin<IO<Unit>> Reordered(Seq<Key> moving, Key target, Placement placement) {
        HashSet<Key> moved = toHashSet(moving);
        Seq<Key> rest = Current.Map(Identity).Filter(key => !moved.Contains(key)).Strict();
        return rest.Position(target)
            .Map(at => placement == Placement.After ? at + 1 : at)
            .Map(at => Ordering.Write(EditPhase.Commit, rest.Take(at) + moving + rest.Skip(at)))
            .ToFin(Fault.Of(UIReason.Missing, target));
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
            ? Chosen.Filter(static chosen => chosen.Settable).Map(chosen => chosen.Edited(new Edit<Selection>(EditPhase.Commit,
                selection => selection.Pressed(Current.Map(Identity), key, KeyModifiers.Primary, clicked: true))))
            : Open.Map(open => open.Settable ? Some(open.Write(EditPhase.Commit, open.Value.IfNone([]).SymmetricExcept([key]))) : None)
                .IfNone(() => Layout.Map(_ => Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([Unfolding(key)]) })));

    private Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);

    // --- [ACTIONS]

    private Seq<Command<Unit>> Acting(Seq<Command<T>> actions, T item) {
        Snapshot<T> targets = Held(Chosen.Bind(static chosen => chosen.Value)
            .Filter(chosen => Arrangement is not (Arrangement.Sheets or Arrangement.List { ExpandSelection: true }) && chosen.Holds(Identity(item)))
            .Map(chosen => Current.Filter(held => chosen.Holds(Identity(held)))).IfNone([item]));
        return Strip<T>.Listed(actions, targets);
    }
}
