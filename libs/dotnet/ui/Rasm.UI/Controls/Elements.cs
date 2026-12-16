using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record OutlineRow<T>(T Item, Key Key, int Depth, Option<bool> Open) where T : notnull;

public sealed record Elements<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component where T : notnull {

    // --- [STATE]

    private static readonly Key s_added = new Key.Named(nameof(Added));
    private static readonly StyleRole s_current = new(StyleRole.Card);

    public Arrangement Arrangement { get; init; } = new Arrangement.List();
    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Func<T, bool> Holds { get; init; } = static _ => true;
    public Option<Func<T, float>> Weight { get; init; }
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

    public override View Drawn(Context context) => (this with { Face = value => Face(value).In(context.Format.Culture) }).Laid(context);

    private View Laid(Context context) {
        Seq<OutlineRow<(T Item, Item<T> Face)>> rows = Arrangement is Arrangement.Table or Arrangement.Tabs ? [] : Rows(context,
            Arrangement is Arrangement.Outline ? Children.IfNone(static () => static _ => []) : static _ => []).Strict();
        View drawn = Arrangement switch {
            Arrangement.List list => Listed(rows, context, list),
            Arrangement.Form or Arrangement.Outline => Listed(rows, context, new Arrangement.List { Height = Sizing.Fill, ScrollChosenIntoView = true }),
            Arrangement.Frames frames => Frames(rows, context, frames),
            Arrangement.Sheets sheets => Sheets(rows, context, sheets),
            Arrangement.Gallery gallery => Gallery(rows, context, gallery),
            Arrangement.Icons => Segmented(rows, static (row, _) => row.Item.Face.Icon.Map(static icon => (View)new Glyph(icon)).IfNone(() => new Text(row.Item.Face.Name))),
            Arrangement.Line or Arrangement.Sentence => Segmented(rows, (row, held) => Faced(context, row.Item.Face, held).Stretched(PhysicalAxis.Horizontal)),
            Arrangement.Table => Tabulated(),
            Arrangement.Tabs => Tabbed(Current.Filter(Holds).Strict()),
        };
        return Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;
    }

    private Seq<OutlineRow<(T Item, Item<T> Face)>> Rows(Context context, Func<T, Seq<T>> children)
        => Outliner.Flatten(
            Current.Filter(Holds).Map(Paired),
            held => children(held.Item).Map(Paired),
            held => Identity(held.Item),
            held => !Find.Terms.IsEmpty || Opened(Identity(held.Item)),
            held => Find.Terms.IsEmpty || (held.Face.Name.Cons(held.Face.Note.ToSeq()) + held.Face.Terms + held.Face.Section.ToSeq()).Exists(text => Find.Matches(text, context.Format.Culture)));

    private (T Item, Item<T> Face) Paired(T item) => (item, Face(item));

    // --- [ROWS]

    private View Listed(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Context context, Arrangement.List list) {
        Part.Choose choose = Chooser(rows) with { Reveal = list.ScrollChosenIntoView };
        View scroll = choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Vertical, Sectioned(rows, section => new Flex(PhysicalAxis.Vertical, section.Map(row =>
                member(Element(context, row, Held([row.Item.Item])), row.Key))) { Gap = Gap.Row }.Stretched(PhysicalAxis.Horizontal))
                + Addition.ToSeq()) { Gap = Gap.Row }.Stretched(PhysicalAxis.Horizontal)) {
            KeepsEnd = Follows,
            BoxSizing = new BoxSizing(Sizing.Fill, list.Height),
            Style = new(StyleRole.Flex) { States = list.Compact ? [StyleState.Compact] : [] },
            Behavior = Transfers(choose),
            Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.Tree : AccessRole.List },
        });
        return list.Height is Sizing.Fixed ? scroll : Resized(scroll, rows.Count * context.Theme.Control);
    }

    private View Resized(View list, float full)
        => (from layout in Layout
            let key = Unfolding(new Key.Named(nameof(SessionLayout.Sized)))
            from range in AxisRange.Validated(full, 0f).ToOption()
            let plane = new PlotPlane.Track(PhysicalAxis.Vertical, new Axis.Linear(range))
            let length = layout.Sized.Find(key)
            select (View)new Flex(PhysicalAxis.Vertical,
                length.Map(held => list with { BoxSizing = list.BoxSizing with { Height = new Sizing.Fixed(new Metric.Points(held)) } }).IfNone(list),
                (Form.Resizer(Form.Sized(key, layout, Relaid), key, Items.Name, length.IfNone(full), Some(full), plane) with {
                    Face = static (_, _) => new Layers { Style = new(StyleRole.Grip) }.Stretched(PhysicalAxis.Horizontal),
                }).Drawn(plane) with {
                    BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
                }) {
                BoxSizing = list.BoxSizing,
            }).IfNone(list);

    private Flex Element(Context context, OutlineRow<(T Item, Item<T> Face)> row, Snapshot<T> held)
        => new(PhysicalAxis.Vertical,
            Seq<View>(new Flex(PhysicalAxis.Horizontal,
                (Children.IsSome, row.Item.Face.Body.IsEmpty) switch {
                    (true, _) => Outliner.Lead(row, Toggling(row.Key)),
                    (false, false) => [Outliner.Chevron(Opened(row.Key), Toggling(row.Key))],
                    (false, true) => [],
                }
                + Faced(context, row.Item.Face, held).Cons(
                    (Children.IsSome ? row.Item.Face.Section.Map(static section => (View)new Text(section) { Role = TypeRole.Note }).ToSeq() : [])
                    + Children.Map(children => children(row.Item.Item).Count).Filter(static count => count > 0)
                        .Map(count => (View)new Text(count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }).ToSeq()
                    + row.Item.Face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
                    + row.Item.Face.Value.Map(value => Form.Control(value, held)).ToSeq()
                    + Actioned(row.Item.Face, held)
                    + (Removable && Items.Settable && !row.Item.Face.Pinned ? Some(Items.Write(EditPhase.Commit, Current.Filter(item => Identity(item) != row.Key))) : None).Map(static remove => (View)new Layers {
                        Style = new(StyleRole.Dismiss),
                        Behavior = Behavior.None with { Part = new Part.Press(_ => remove) { Delete = remove } },
                        Spoken = Accessible.Derived with { Role = AccessRole.Button },
                    }).ToSeq())) {
                Align = UnitPoint.Leading,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            })
            + (Opened(row.Key) ? Bodied(row.Item.Face, held, row.Key, Layout, Relaid, Pictures) : [])) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = row.Open.Map(static _ => PhysicalAxis.Vertical) },
            Behavior = Behavior.None with { Menu = Acting(row.Item.Face.Actions, row.Item.Item) },
            Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.ListItem, Label = row.Item.Face.Name, Expanded = row.Open },
        };

    private Flex Faced(Context context, Item<T> face, Snapshot<T> held)
        => new(PhysicalAxis.Horizontal,
            face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + face.Picture.Map(picture => LivePicture.Pictured(picture, Pictures)).ToSeq()
            + Seq(Captioned(held, face, new Text(Find.Marked(face.Name, context.Format.Culture)) { Role = TypeRole.Label, MaxLines = 1 }))
            + face.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()
            + face.On.Map(on => Form.Control(on, held)).ToSeq()) {
            Align = UnitPoint.Leading,
        };

    internal static Seq<View> Bodied(Item<T> face, Snapshot<T> held, Key key, Option<SessionLayout> layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid,
        Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures)
        => face.Body.IsEmpty ? [] : [new Form<T>(held, face.Body) { Layout = layout.IfNone(() => new SessionLayout(key)), Relaid = relaid, Pictures = pictures }];

    private static Seq<View> Actioned(Item<T> face, Snapshot<T> held)
        => face.Actions.IsEmpty
            ? []
            : [new View.Layers(new Strip<T>(face.Actions.Map(static action => (Row<T>)action), held) { Axis = PhysicalAxis.Horizontal }) { Style = new(StyleRole.Actions) }];

    // --- [TILES]

    private View Captioned(Snapshot<T> held, Item<T> face, View caption)
        => (from rename in Renamed
            from item in held.Targets.Head
            let name = new Bound<string>(Identity(item), face.Name, Some(face.Name), edit => rename(item, edit)) { Settable = true, Format = Items.Format }
            select caption with {
                Behavior = caption.Behavior with { Part = new Part.Enter(name, new TextRules()) },
                Spoken = Accessible.Derived with { Role = AccessRole.TextBox, Label = name.Name, Value = name.Value.Map(static text => (AccessValue)new AccessValue.Text(text)) },
            }).IfNone(caption);

    private View Carded(OutlineRow<(T Item, Item<T> Face)> row, int index, BoxSizing sizing, Look style, Option<Metric> minimum = default) {
        Snapshot<T> held = Held([row.Item.Item]);
        Item<T> face = row.Item.Face;
        Option<Shortcut> shortcut = Numbered && ConsoleKey.D1 + index <= ConsoleKey.D9
            ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + index) { Modifiers = KeyModifiers.None })
            : None;
        View name = Captioned(held, face, new Text(face.Name) { Role = TypeRole.Label, MaxLines = 1 });
        Option<View> caption = Arrangement is Arrangement.Sheets { Callouts: true } ? None
            : Some(minimum.Map(width => (View)new Fitted(name with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill with { Limits = new Limits(width, None) } },
            }, new Layers())).IfNone(name));
        Seq<View> body = Arrangement is Arrangement.Sheets ? [] : Bodied(face, held, row.Key, Layout, Relaid, Pictures);
        View card = Card(face, held, body, shortcut, Pictures, caption);
        return card with {
            BoxSizing = sizing,
            Style = style,
            Behavior = card.Behavior with { Menu = Acting(face.Actions, row.Item.Item) },
        };
    }

    private View Gallery(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Context context, Arrangement.Gallery gallery) {
        float basis = gallery.Tile.Based(context.Theme.Control * (float)Aspect, context.Width, context.Theme);
        int count = basis > 0f ? int.Clamp(int.CreateSaturating(context.Width / basis), 1, int.Max(2, rows.Count)) : 1;
        Tracks columns = new(toSeq(Enumerable.Repeat(Sizing.Fill, count)));
        Part.Choose choose = Chooser(rows);
        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Vertical, Sectioned(rows, section => new Grid(columns, [section.Map((row, index) => {
                int span = gallery.FillOdd && count >= 2 && index is 0 && (int.IsOddInteger(section.Count) || !Find.Terms.IsEmpty) ? 2 : 1;
                BoxSizing sizing = BoxSizing.Content with { Width = Sizing.Fill, Span = new CellSpan(span, 1), Aspect = Factor.Clamped((float)Aspect * span) };
                return member(Carded(row, index, sizing, new Look(StyleRole.Card)), row.Key);
            })]).Stretched(PhysicalAxis.Horizontal)) + Addition.ToSeq()) { Gap = Gap.Group }.Stretched(PhysicalAxis.Horizontal)) {
            Behavior = Transfers(choose),
        }.Grown());
    }

    private View Frames(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Context context, Arrangement.Frames frames) {
        SolvedTheme theme = context.Theme;
        Seq<(OutlineRow<(T Item, Item<T> Face)> Row, float Weight)> weighted = rows
            .Map(row => (Row: row, Weight: Weight.Map(weight => float.Max(0f, weight(row.Item.Item))).IfNone(1f)))
            .Filter(static item => item.Weight > 0f && float.IsFinite(item.Weight)).Strict();
        Seq<OutlineRow<(T Item, Item<T> Face)>> shown = weighted.Map(static item => item.Row).Strict();
        Part.Choose choose = Chooser(shown);
        Behavior transfers = Transfers(choose);
        return frames.Compact.Match(
            Some: compact => context.Width < theme.Points(compact.BelowWidth)
                ? Film(compact.Compact)
                : new Fitted(Film(frames) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = new Limits(compact.BelowHeight, None) }) },
                    Film(compact.Compact)) { Along = PhysicalAxis.Vertical },
            None: () => Film(frames));

        View Film(Arrangement.Frames film) {
            float height = film.Height.Based(theme.Control, context.Width, theme);
            float rest = film.Rest.Based(height, context.Width, theme);
            float least = film.Rest.Limits.Solved(theme).Least;
            Option<Key> lead = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead).Filter(key => choose.Keys.Exists(held => held == key));
            Option<int> over = Hover.Bind(key => choose.Keys.Position(key));
            float selected = film.Chosen.Map(theme.Points).IfNone(float.Max(rest, height * (float)Aspect));
            float delta = film.Hovered.Map(theme.Points).IfNone(float.Max(0f, (selected - rest) * (float)Fraction.Half));
            float gap = theme.Points(Gap.Cell);
            bool dense = Weight.IsNone && least < rest && shown.Count * rest + (lead.IsSome ? float.Max(0f, selected - rest) : 0f) + gap * int.Max(0, shown.Count - 1) > context.Width;
            float spacing = dense ? film.DenseGap.Map(theme.Points).IfNone(gap) : gap;
            float room = float.Max(0f, context.Width - spacing * int.Max(0, shown.Count - 1) - (Added.IsSome ? height + spacing : 0f));
            double total = weighted.Sum(static item => (double)item.Weight);
            int? hovered = over.ToNullable();
            Seq<Option<float>> fixedWidths = weighted.Map((item, index) => (Weight.IsSome, lead == Some(item.Row.Key), dense, hovered) switch {
                (true, _, _, _) => Some((float)(room * (item.Weight / total))),
                (false, true, _, _) => Some(selected),
                (false, false, false, _) => Some(rest),
                (false, false, true, int at) when at == index => Some(rest),
                (false, false, true, int at) => film.Neighbours.At(int.Abs(index - at) - 1).Map(theme.Points),
                (false, false, true, null) => None,
            }).Strict();
            int elastic = fixedWidths.Count(static width => width.IsNone);
            float fixedTotal = fixedWidths.Sum(static width => width.IfNone(0f));
            float normal = elastic is 0 ? rest : float.Clamp((room - fixedTotal) / elastic, least, float.Max(rest, least));
            float excess = fixedTotal - (shown.Count - elastic) * least;
            float reduction = dense && excess > 0f ? float.Clamp((room - shown.Count * least) / excess, 0f, 1f) : 1f;
            float Reduced(float width) => float.Lerp(least, float.Max(least, width), reduction);
            float borrow = Weight.IsSome ? 0f : float.Min(delta, lead.IsSome ? float.Max(0f, Reduced(selected) - rest) : float.Max(0f, room - fixedTotal - elastic * least));
            StyleSheet band = new([(StyleRole.Flex, ViewStyle.Unpainted with {
                Lengths = [(StyleLength.Gap, new Metric.Points(spacing))],
                States = [(StyleState.HoverWithin, new ViewStyle {
                    Within = [(s_current, new ViewStyle {
                        States = [(StyleState.Chosen, new ViewStyle {
                            Aspect = Ratio(Reduced(selected) - borrow), States = [(StyleState.HoverWithin, new ViewStyle { Aspect = Ratio(Reduced(selected)) })],
                        })],
                    })],
                })],
            })]);
            return choose.Drawn(member => new Scroll(PhysicalAxis.Horizontal,
                new Flex(PhysicalAxis.Horizontal, weighted.Zip(fixedWidths).Map((pair, index) => {
                    OutlineRow<(T Item, Item<T> Face)> row = pair.First.Row;
                    float width = dense ? pair.Second.Map(Reduced).IfNone(normal) : pair.Second.IfNone(normal);
                    bool active = lead == Some(row.Key);
                    ViewStyle shape = new() {
                        Aspect = Ratio(width),
                        Lengths = [(StyleLength.Inset, new Metric.Points(0f))],
                        States = [(StyleState.HoverWithin, new ViewStyle { Aspect = Ratio(active ? width : width + borrow) })],
                    };
                    Look style = new(active && Weight.IsNone ? s_current : StyleRole.Card) { Rules = new([(StyleRole.Card, shape)]) };
                    BoxSizing sizing = new(Sizing.Content, new Sizing.Fixed(new Metric.Points(height)));
                    return member(Carded(row, index, sizing, style, film.CaptionMin), row.Key);
                }) + Addition.ToSeq()) { Style = new(StyleRole.Flex) { Rules = band } }) {
                BoxSizing = new BoxSizing(Sizing.Fill, film.Height),
                Behavior = transfers,
            });

            Factor Ratio(float width) => height > 0f ? Factor.Clamped(width / height) : Factor.Unit;
        }
    }

    private View Sheets(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Context context, Arrangement.Sheets sheets) {
        SolvedTheme theme = context.Theme;
        float width = theme.Points(sheets.Width);
        float height = width / (float)sheets.Aspect;
        float pitch = sheets.Pitch.Clamped(sheets.Rise.Map(theme.Points).IfNone(height), theme);
        float beat = theme.Points(Gap.Row);
        Metric dot = new Metric.Points(theme.Points(Gap.Cell));
        Stroke guide = new(new ColorValue.Ink(Ink.Soft)) {
            Patterns = PathEffect.Dash.Validated([beat, beat]).ToOption().Map(static dash => Seq<PathEffect>(dash)).ToSeq(),
        };
        View rail = new Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center,
            new Mark(new Figure.Path([new Vector2(0f, (float)Fraction.Half), new Vector2(1f, (float)Fraction.Half)])) {
                Style = new(StyleRole.Line) { Rules = new([(StyleRole.Line, new ViewStyle { Strokes = Seq(guide) })]) },
            }.Grown())) { BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(dot)) };
        StyleSheet rules = new([(StyleRole.Flex, ViewStyle.Unpainted with {
            Reverse = true, Lengths = [(StyleLength.Gap, new Metric.Points(0f))],
        })]);
        Part.Choose choose = Chooser(rows);
        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, rows.Map((row, index) => {
            Item<T> face = row.Item.Face;
            bool open = Chosen.Bind(static chosen => chosen.Value).Exists(current => current.Holds(row.Key)) || Opened(row.Key);
            BoxSizing size = new(new Sizing.Fixed(sheets.Width), new Sizing.Fixed(new Metric.Points(height)));
            Look look = new(StyleRole.Card) { Transform = sheets.Tilt };
            View tile = Carded(row, index, size, look);
            View header = sheets.Callouts
                ? new Flex(PhysicalAxis.Horizontal, tile, rail, new Layers {
                    Style = new(face.Omitted ? StyleRole.Ring : StyleRole.Handle),
                    BoxSizing = new BoxSizing(new Sizing.Fixed(dot), new Sizing.Fixed(dot)),
                },
                    Captioned(Held([row.Item.Item]), face, new Text(face.Name) { Role = TypeRole.Label })) { Align = UnitPoint.Center }
                : tile;
            View shown = open || index == rows.Count - 1 || pitch.CompareTo(height) is 0
                ? header
                : new Layers(header) {
                    BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Points(pitch))),
                    Align = UnitPoint.Start,
                };
            Seq<View> body = open ? Bodied(face, Held([row.Item.Item]), row.Key, Layout, Relaid, Pictures) : [];
            return member(new Flex(PhysicalAxis.Vertical, shown.Cons(body)) {
                Style = new(StyleRole.ListRow) {
                    States = face.Omitted ? [StyleState.Muted] : [],
                    Rules = new([(StyleRole.ListRow, new ViewStyle {
                        Lengths = [(StyleLength.Inset, new Metric.Points(0f)), (StyleLength.Extent, new Metric.Points(0f))],
                    })]),
                },
                Behavior = tile.Behavior,
                Spoken = tile.Spoken,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }, row.Key);
        }) + Addition.ToSeq()) { Style = new(StyleRole.Flex) { Rules = rules }, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } }) {
            Behavior = Transfers(choose),
        }.Grown());
    }

    private View Segmented(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Func<OutlineRow<(T Item, Item<T> Face)>, Snapshot<T>, View> faced)
        => Chooser(rows).Drawn(member => new Flex(PhysicalAxis.Horizontal, rows.Map(row => member(faced(row, Held([row.Item.Item])) with {
            Behavior = Behavior.None with { Menu = Acting(row.Item.Face.Actions, row.Item.Item) },
        }, row.Key))));

    private View Tabbed(Seq<T> items) {
        HashMap<Key, (T Item, Item<T> Face)> keyed = toHashMap(items.Map(item => (Identity(item), Paired(item))));
        return Chosen.Match<View>(
            Some: chosen => new Tabs(items.Map(Identity), key => keyed.Find(key).Map(static row => new Item<Key>(row.Face.Name) {
                Icon = row.Face.Icon, Note = row.Face.Note, Picture = row.Face.Picture, Progress = row.Face.Progress,
                Pinned = row.Face.Pinned, Terms = row.Face.Terms,
            }).IfNone(() => new Item<Key>(key.Identifier)), chosen.Focused(held => held.Lead || items.Head.Map(Identity),
                static (_, key) => new Selection.One(Some(key)))) {
                Order = Ordering,
                Hovered = Hovering(key => keyed.Find(key).Map(static row => row.Item)),
                Activated = Activating(key => keyed.Find(key).Map(static row => row.Item)),
                Content = Some<Func<Key, View>>(key => keyed.Find(key).Bind(row => Bodied(row.Face, Held([row.Item]), key, Layout, Relaid, Pictures).Head)
                    .IfNone(static () => new Layers())),
            },
            None: () => new Flex(PhysicalAxis.Horizontal, items.Map(item => (View)new Text(keyed[Identity(item)].Face.Name))));
    }

    private Table<T> Tabulated() {
        Seq<T> items = Current.Filter(Holds).Strict();
        HashMap<Key, T> keyed = toHashMap(items.Map(item => (Identity(item), item)));
        Seq<Column<T>> columns = Group.Derived<T>().Bind(static group => group.Rows).Bind(Fields).Map(Column.Of);
        return new Table<T>(new Content<Seq<T>>.Ready(items), Identity, columns) {
            Chosen = Chosen,
            Hovered = Hovering(keyed.Find),
            Activated = Activating(keyed.Find),
            Actions = item => Acting(Face(item).Actions, item),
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

    internal static View Card(Item<T> face, Snapshot<T> held, Seq<View> body, Option<Shortcut> shortcut, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures, Option<View> caption)
        => new Layers(
            face.Picture.Map(picture => LivePicture.Pictured(picture, pictures)).IfNone(() => new Layers { Style = new(StyleRole.Well) }).Grown(),
            new Flex(PhysicalAxis.Vertical,
                Seq<View>(new Flex(PhysicalAxis.Horizontal,
                    shortcut.Map(static key => (View)new Text(key.Spelled) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }).ToSeq()
                    + face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
                    + caption.ToSeq()
                    + face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
                    + face.On.Map(on => Form.Control(on, held)).ToSeq()) { Align = UnitPoint.Leading })
                + face.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note }).ToSeq()
                + face.Value.Map(value => Form.Control(value, held)).ToSeq()
                + body
                + Actioned(face, held)) {
                Style = new(StyleRole.OverlayCaption),
                Align = UnitPoint.Bottom,
            }.Grown()) {
            Style = new(StyleRole.Card),
            Spoken = Accessible.Derived with { Label = face.Name, Help = face.Note, Shortcut = shortcut },
        };

    // --- [CHOICE]

    private Option<View> Addition
        => Added.Map(add => (View)new Layers(new Layers { Style = new(StyleRole.Add) }) {
            Key = s_added,
            Style = new(StyleRole.ListRow),
            Behavior = Behavior.None with { Part = new Part.Press(_ => add) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        });

    private Seq<View> Sectioned(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Func<Seq<OutlineRow<(T Item, Item<T> Face)>>, View> section)
        => toSeq(rows.GroupAdjacent(row => Children.IsSome ? None : row.Item.Face.Section)).Bind(group =>
            group.Key.Map(static name => (View)new Text(name) {
                Role = TypeRole.Label,
                Style = new(StyleRole.Header),
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
                Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }).ToSeq().Add(section(toSeq(group).Strict())));

    private Behavior Transfers(Part.Choose choose)
        => Behavior.None with {
            Lift = choose.Lifted.Map(static lift => new Lift(lift)),
            Drop = Dropped,
        };

    private Part.Choose Chooser(Seq<OutlineRow<(T Item, Item<T> Face)>> rows) {
        HashMap<Key, T> keyed = toHashMap(rows.Map(static row => (row.Key, row.Item.Item)));
        return new Part.Choose(rows.Map(static row => row.Key).Strict(), Chosen) {
            Order = Ordering,
            Ordered = Ordered,
            Removable = Removable,
            Pinned = toHashSet(rows.Filter(static row => row.Item.Face.Pinned).Map(static row => row.Key)),
            Lifted = Lifted.Map<Func<Seq<Key>, IO<Transfer>>>(lift => {
                HashMap<Key, Seq<T>> chains = Chains(rows);
                return moving => IO.pure(lift(moving.Choose(chains.Find)));
            }),
            Viewed = Viewed,
            Hovered = Hovering(keyed.Find),
            Activated = Activating(keyed.Find),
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
        Seq<Key> rest = Current.Map(Identity).Filter(key => !moving.Exists(held => held == key)).Strict();
        return rest.Position(target)
            .Map(at => placement == Placement.After ? at + 1 : at)
            .Map(at => Ordering.Write(EditPhase.Commit, rest.Take(at) + moving + rest.Skip(at)))
            .ToFin(Fault.Of(UIReason.Missing, target));
    }

    // --- [ITEMS]

    private static HashMap<Key, Seq<T>> Chains(Seq<OutlineRow<(T Item, Item<T> Face)>> rows)
        => toHashMap(rows.Zip(rows.Scan(Seq<T>(), static (chain, row) => chain.Take(row.Depth).Add(row.Item.Item)).Tail, static (row, chain) => (row.Key, chain)));

    private Snapshot<T> Held(Seq<T> targets) => new(targets, (_, edit) => Applied(targets.Map(Identity), edit)) { Format = Items.Format };

    private IO<Unit> Applied(Seq<Key> keys, Edit<T> edit)
        => Items.Edited(new Edit<Seq<T>>(edit.Phase, items => items.Traverse(item => keys.Exists(key => key == Identity(item)) ? edit.Change(item) : item).As()));

    private bool Opened(Key key)
        => Open.Bind(static open => open.Value).Map(open => open.Contains(key)).IfNone(() => Layout.Exists(layout => layout.Unfolded.Contains(Unfolding(key))));

    private Option<IO<Unit>> Toggling(Key key)
        => Open.Map(open => open.Settable ? Some(open.Write(EditPhase.Commit, open.Value.IfNone([]).SymmetricExcept([key]))) : None)
            .IfNone(() => Layout.Map(_ => Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([Unfolding(key)]) })));

    private Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);

    // --- [ACTIONS]

    private Seq<Command<Unit>> Acting(Seq<Command<T>> actions, T item) {
        Snapshot<T> targets = Held(Chosen.Bind(static chosen => chosen.Value).Filter(chosen => chosen.Holds(Identity(item))).Map(chosen => Current.Filter(held => chosen.Holds(Identity(held)))).IfNone([item]));
        return Strip<T>.Listed(actions, targets);
    }
}

public sealed record Board<T>(Seq<T> Items, Func<T, Item<T>> Face, Func<T, Key> Identity, Metric Tile) : View.Component where T : notnull {
    public Func<T, CellSpan> Span { get; init; } = static _ => new(1, 1);
    public Factor Cell { get; init; } = Factor.Unit;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) => (this with { Face = value => Face(value).In(context.Format.Culture) }).Laid(context);

    private View Laid(Context context) {
        float tile = context.Theme.Points(Tile);
        int columns = tile > 0f ? int.Max(1, int.CreateSaturating(context.Width / tile)) : 1;
        return new Part.Choose(Items.Map(Identity), Chosen).Drawn(member => new Grid(new Tracks(toSeq(Enumerable.Repeat(Sizing.Fill, columns))), [Items.Map(item => member(Placed(item, columns, context.Format), Identity(item)))]) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        });
    }

    private View Placed(T item, int columns, QuantityFormat format) {
        Item<T> face = Face(item);
        Key key = Identity(item);
        Snapshot<T> held = new([item], (_, _) => IO.fail<Unit>(Fault.Of(UIReason.Derived, key))) { Format = format };
        CellSpan wanted = Span(item);
        CellSpan span = new(int.Clamp(wanted.Columns, 1, columns), int.Max(1, wanted.Rows));
        return Elements<T>.Card(face, held, Elements<T>.Bodied(face, held, key, Layout, Relaid, Pictures), None, Pictures, Some<View>(new Text(face.Name) { Role = TypeRole.Label })) with {
            Key = key,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Span = span, Aspect = Factor.Validated(span.Columns * (float)Cell / span.Rows).ToOption() },
        };
    }
}

internal sealed record LivePicture(ItemPicture.Live Picture, Option<Fin<ImageSource>> Shown) : View.Component {
    public override View Drawn(Context context)
        => Shown.Match(
            Some: static shown => shown.Match(
                Succ: static source => new Layers(Well([]), Covered(source).Grown()),
                Fail: static reason => Well([StyleState.Refused]) with { Behavior = Behavior.None with { Help = Some<View>(new Text(reason.Message) { Role = TypeRole.Note }) } }),
            None: static () => Well([]));

    internal static View Pictured(ItemPicture picture, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures)
        => picture switch {
            ItemPicture.Still still => Covered(still.Source),
            ItemPicture.Drawn drawn => drawn.View,
            ItemPicture.Live live => new LivePicture(live, pictures(live)),
        };

    private static Image Covered(ImageSource source) => new(source) { Rules = new ImageRules { Fit = ImageFit.Cover } };

    private static View Well(HashSet<StyleState> states) => new Layers { Style = new(StyleRole.Well) { States = states } }.Grown();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Outliner {
    private static readonly View s_blank = Faced(open: false) with { Style = new(StyleRole.Chevron) { Opacity = Fraction.MinValue } };

    public static Seq<OutlineRow<T>> Flatten<T>(Seq<T> roots, Func<T, Seq<T>> children, Func<T, Key> key, Func<T, bool> open, Func<T, bool> kept) where T : notnull
        => roots.Bind(root => toSeq(SuperEnumerable.TraverseDepthFirst((Item: root, Depth: 0, Opened: open(root)), node => node.Opened ? children(node.Item).Map(item => (Item: item, Depth: node.Depth + 1, Opened: open(item))) : [])))
            .Strict().Rev()
            .Fold(Seq<OutlineRow<T>>(), (below, node) => Gathered(below, node, children, key, kept));

    public static Seq<View> Lead<T>(OutlineRow<T> row, Option<IO<Unit>> toggle) where T : notnull
        => toSeq(Enumerable.Repeat(Chevron(None, None), row.Depth)).Add(Chevron(row.Open, toggle));

    public static View Chevron(Option<bool> open, Option<IO<Unit>> toggle)
        => open.Map(shown => Toggled(Faced(shown) with { Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Expanded = shown } }, toggle)).IfNone(s_blank);

    private static View Toggled(View chevron, Option<IO<Unit>> toggle)
        => toggle.Map(run => chevron with { Behavior = Behavior.None with { Part = new Part.Press(_ => run) } }).IfNone(chevron);

    private static View.Layers Faced(bool open) => new() { Style = new(StyleRole.Chevron) { States = open ? [StyleState.Chosen] : [] } };

    private static Seq<OutlineRow<T>> Gathered<T>(Seq<OutlineRow<T>> below, (T Item, int Depth, bool Opened) node, Func<T, Seq<T>> children, Func<T, Key> key, Func<T, bool> kept) where T : notnull
        => (Holding: node.Opened ? below.Head.Exists(next => next.Depth > node.Depth) : SuperEnumerable.TraverseDepthFirst(node.Item, item => children(item)).Skip(1).Any(kept), Kept: kept(node.Item)) switch {
            (true, _) => new OutlineRow<T>(node.Item, key(node.Item), node.Depth, Some(node.Opened)).Cons(below),
            (false, true) => new OutlineRow<T>(node.Item, key(node.Item), node.Depth, None).Cons(below),
            (false, false) => below,
        };
}
