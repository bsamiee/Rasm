using System.Globalization;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SuperLinq;

namespace Rasm.Skia.Controls;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Exhibit(Key Key, Item<Key> Item, Func<Tier, StyleState, View> Content) {
    public Exhibit(Key key, Item<Key> item, View content) : this(key, item, (_, _) => content) { }

    public Exhibit(string name, View content) : this(new Key.Named(name), new Item<Key>(name), content) { }
}

public sealed record Catalog(params Seq<Exhibit> Exhibits) : View.Component {
    public Seq<Tier> Tiers { get; init; } = toSeq(Tier.Items);
    public Seq<StyleState> States { get; init; } = toSeq(StyleState.Items);
    public Search Find { get; init; } = Search.Everything;
    public Option<Bound<string>> Query { get; init; }
    public Option<Bound<Key>> Selected { get; init; }
    public bool Headers { get; init; } = true;
    public Sizing Column { get; init; } = Sizing.Content with { Limits = new Limits(new Metric.Controls(14f), None) };

    public override View Drawn(Context context) {
        CultureInfo culture = context.Format.Culture;
        Search query = Query.Bind(static held => held.Value).Map(Search.Of).IfNone(Search.Everything);
        Seq<Exhibit> matching = Exhibits.Distinct(static exhibit => exhibit.Key)
            .Map(exhibit => exhibit with { Item = exhibit.Item.In(culture) })
            .Filter(exhibit => Find.Matches(exhibit.Item, culture) && query.Matches(exhibit.Item, culture)).Strict();
        bool offersMatrix = !Tiers.IsEmpty && !States.IsEmpty;
        Option<View> content = matching.IsEmpty ? None : Selected.Map(Selection) || (offersMatrix ? Some(Matrix(matching)) : None);
        return Query.Map(bound => new Flex(PhysicalAxis.Vertical, [
            new TextField(bound) { Key = Editing.Key.Slot.Search, Form = ControlForm.Search, Clears = true, PreserveOnBlur = true },
            .. content.ToSeq(),
        ]) { Gap = Gap.Row }.Grown()).IfNone(() => content.IfNone(Empty));

        View Selection(Bound<Key> selected) {
            HashMap<Key, Exhibit> indexed = toHashMap(matching.Map(static exhibit => (exhibit.Key, exhibit)));
            Tabs tabs = new(matching.Map(static exhibit => exhibit.Key), key => indexed[key].Item, selected with {
                Value = selected.Value.Filter(indexed.ContainsKey) || matching.Head.Map(static exhibit => exhibit.Key),
            }) {
                Content = offersMatrix ? Some<Func<Key, View>>(key => Matrix([indexed[key]])) : None,
                Ordered = false,
                Removable = false,
            };
            return offersMatrix ? tabs.Grown() : tabs;
        }

        View Matrix(Seq<Exhibit> shown) {
            int offset = Headers ? 1 : 0;
            Seq<(Tier Value, Key Key, string Name)> tiers = Axis(Tiers, toSeq(Tier.Items));
            Seq<(StyleState Value, Key Key, string Name)> states = Axis(States, toSeq(StyleState.Items));
            Key scope = Key.IfNone(static () => new Key.Named(nameof(Catalog)));
            Tracks tracks = new((Headers ? Seq(Sizing.Content) : []) + states.Map(_ => Column)) { Shared = Editing.Key.Slot.Grid.Under(scope) };
            BoxSizing fill = BoxSizing.Content with { Width = Sizing.Fill };
            BoxSizing sticky = new(Sizing.Content, Sizing.Fill) { Sticks = PhysicalAxis.Horizontal };
            Option<float> width = Column.Definite(context.Theme);
            Seq<(Exhibit Entry, Option<View> Section, Seq<View> Captions)> specimens = toSeq(shown.Lag(1, Decorate)).Strict();
            Option<View> heading = Headers
                ? Some<View>(Row(new Key.Named(nameof(Headers)), 0, new ElementStyle(StyleRole.Header), [
                    Empty with { BoxSizing = sticky },
                    .. states.Map((held, col) => Cell(Label(held.Name, StyleRole.Header, TypeRole.Label), held.Key, held.Name, PhysicalAxis.Horizontal, col + 1)),
                ])) : None;
            return new Scroll(PhysicalAxis.Horizontal, new PanelPage(heading, tiers.Map(TierRow)) {
                StickyHeading = true,
                HeaderExtras = Headers ? [Divider(PhysicalAxis.Vertical)] : [],
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Grid,
                    Label = Spoken.Label.IfNone(nameof(Catalog)),
                    Grid = new AccessGrid { RowCount = tiers.Count + offset, ColumnCount = states.Count + offset },
                },
            }.Grown()) { Key = Editing.Key.Slot.Grid }.Grown();

            (Exhibit Entry, Option<View> Section, Seq<View> Captions) Decorate(Exhibit entry, Exhibit? prior)
                => (entry, entry.Item.Section.Filter(_ => Headers && entry.Item.Section != (prior?.Item.Section ?? None))
                    .Map<View>(name => Label(name, StyleRole.Section, TypeRole.Label) with {
                        Key = Editing.Key.Slot.Fragment.Under(entry.Key),
                        Spoken = Accessible.Derived with { Role = AccessRole.Heading, Label = name },
                    }), Headers ? [new Flex(PhysicalAxis.Horizontal, [
                        .. entry.Item.Icon.Map<View>(static icon => new Glyph(icon)).ToSeq(),
                        Label(entry.Item.Name, StyleRole.Caption, TypeRole.Label),
                        .. entry.Item.Note.Map<View>(note => Label(note, StyleRole.Quiet, TypeRole.Note)).ToSeq(),
                    ]) { Align = UnitPoint.Center }] : []);

            Text Label(string value, StyleRole style, TypeRole type)
                => new(query.Marked(value, Find.Marked(value, culture), [], culture)) { Role = type, MaxLines = 1, Style = new(style) };

            Grid Row(Key key, int row, ElementStyle style, Seq<View> cells, Option<string> label = default)
                => new(tracks, [cells]) {
                    Key = key,
                    Style = style,
                    BoxSizing = fill,
                    Spoken = Accessible.Derived with { Role = AccessRole.Row, Label = label, Grid = new AccessGrid { RowIndex = row } },
                };

            View Cell(View view, Key key, string label, Option<PhysicalAxis> header = default, Option<int> column = default)
                => view with {
                    Key = key,
                    BoxSizing = header == Some(PhysicalAxis.Vertical) ? sticky : fill,
                    Spoken = Accessible.Derived with {
                        Role = AccessRole.GridCell,
                        Label = label,
                        Grid = new AccessGrid { ColumnIndex = column, HeaderAxis = header },
                    },
                };

            View TierRow((Tier Value, Key Key, string Name) tier, int index) {
                int row = index + offset;
                StyleSheet rules = context.Theme.Tiered(tier.Value).Surface.Map(_ => context.Theme.Over(tier.Value, None))
                    .Map(colors => new StyleSheet([(tier.Value.Role, new ViewStyle {
                        Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Fixed(colors.Ground) { Alpha = colors.Opacity })),
                    })])).IfNone(StyleSheet.Empty);
                return Row(tier.Key, row, ElementStyle.None with { Rules = rules }, [
                    .. Headers ? [Cell(Label(tier.Name, StyleRole.Header, TypeRole.Heading), Editing.Key.Slot.Grid, tier.Name, PhysicalAxis.Vertical)] : Seq<View>(),
                    .. states.Map(state => Cell(new Flex(PhysicalAxis.Vertical, specimens.Bind(specimen =>
                        specimen.Section.ToSeq().Add(Sample(specimen.Entry, specimen.Captions, tier.Value, state.Value)))) {
                        Style = Appearance(state.Value) with { Role = tier.Value.Role },
                    }, state.Key, string.Create(culture, $"{tier.Name} {state.Name}"))),
                ], tier.Name);
            }

            View Sample(Exhibit exhibit, Seq<View> captions, Tier tier, StyleState state)
                => new Flex(PhysicalAxis.Vertical, captions.Add(Presented(exhibit.Content(tier, state), state, width))) {
                    Key = exhibit.Key,
                    Gap = Gap.Row,
                    BoxSizing = fill,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = exhibit.Item.Name, Help = exhibit.Item.Note },
                };
        }

        Seq<(T Value, Key Key, string Name)> Axis<T>(Seq<T> shown, Seq<T> declared) where T : notnull {
            HashMap<T, int> positions = toHashMap(declared.Map(static (item, index) => (item, index)));
            return shown.Distinct().Map(item => (item, (Key)new Key.Ordinal((uint)positions[item]), Item.Of(item).In(culture).Name)).Strict();
        }
    }

    private static ElementStyle Appearance(StyleState state)
        => state == StyleState.Rest ? ElementStyle.None : ElementStyle.None with {
            States = [state],
            Motion = state == StyleState.LessMotion ? Some(MotionLevel.Less) : None,
        };

    private static View Presented(View view, StyleState state, Option<float> width) {
        bool force = state != StyleState.Rest && !state.Inherited;
        View Marked(View child) => Presented(child, state, width);
        Seq<Span> Spans(Seq<Span> spans) => spans.Map(span => span with { States = span.States.TryAdd(state) });

        View prepared = state == StyleState.Rest && width.IsNone ? view : view switch {
            Component component => new Adaptive(context => Marked(component.Drawn(context with { Width = width.IfNone(() => context.Width) }))) {
                Key = component.Key,
                BoxSizing = component.BoxSizing,
                Style = component.Style,
                Behavior = component.Behavior,
                Entrance = component.Entrance,
                Spoken = component.Spoken,
            },
            Flex flex => flex with { Views = flex.Views.Map(Marked) },
            Grid grid => grid with { Rows = grid.Rows.Map(row => row.Map(Marked)) },
            List list => list with { Element = key => Marked(list.Element(key)) },
            Scroll scroll => scroll with { Content = Marked(scroll.Content) },
            Layers layers => layers with { Views = layers.Views.Map(Marked) },
            Fitted fitted => fitted with { First = Marked(fitted.First), Others = fitted.Others.Map(Marked) },
            Overflowing overflowing => overflowing with { Views = overflowing.Views.Map(Marked), Rest = hidden => Marked(overflowing.Rest(hidden)) },
            Opening opening => opening with {
                Owner = Marked(opening.Owner),
                Opened = new Lazy<View>(() => Presented(opening.Opened.Value.Styled(Appearance(state)), state, None)),
            },
            Plotted plotted => plotted with {
                Views = plotted.Views.Map(pinned => pinned with { View = Marked(pinned.View) }),
                Crosshair = plotted.Crosshair.Map<Func<Nearest, View>>(draw => nearest => Marked(draw(nearest))),
            },
            Text text when force => text with { Spans = Spans(text.Spans) },
            Mark { Figure: Figure.Label label } mark when force => mark with { Figure = label with { Spans = Spans(label.Spans) } },
            Text or Mark or Glyph or Image or Native => view,
        };
        return force ? prepared.WithState(state) : prepared;
    }
}
