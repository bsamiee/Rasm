using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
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
    public Sizing Column { get; init; } = Sizing.Content with { Min = new StyleLength { Controls = 14f } };

    public override View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Search asked = Find.With(Query);
        Seq<Exhibit> matching = Exhibits.Distinct(static exhibit => exhibit.Key)
            .Map(exhibit => exhibit with { Item = exhibit.Item.In(culture) }).Filter(exhibit => asked.Matches(exhibit.Item, culture)).Strict();
        bool offersMatrix = !Tiers.IsEmpty && !States.IsEmpty;
        return Query.Above((matching.IsEmpty ? Query.Unfound(culture) : Selected.Map(Selection) || (offersMatrix ? Some(Matrix(matching)) : None)).IfNone(Empty));

        View Selection(Bound<Key> selected) {
            Tabs tabs = new(matching.Map(exhibit => new Destination(exhibit.Key, exhibit.Item) {
                Content = offersMatrix ? Some(() => Matrix([exhibit])) : None,
            }), selected with {
                Value = selected.Value.Filter(key => matching.Exists(exhibit => exhibit.Key == key)) || matching.Head.Map(static exhibit => exhibit.Key),
            }) {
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
            Tracks tracks = new((Headers ? Seq(Sizing.Content) : []) + states.Map(_ => Column)) { Shared = Slots.Grid.Under(scope) };
            BoxSizing fill = BoxSizing.Content with { Width = Sizing.Fill };
            BoxSizing sticky = new(Sizing.Content, Sizing.Fill) { Sticks = PhysicalAxis.Horizontal };
            Option<float> width = Column.Definite(context.Theme);
            Seq<(Exhibit Entry, Option<View> Section, Seq<View> Captions)> specimens = toSeq(shown.Lag(1, Decorate)).Strict();
            Option<View> heading = Headers
                ? Some<View>(Row(new Key.Named(nameof(Headers)), 0, new ElementStyle(StyleRole.Header), [
                    Empty with { BoxSizing = sticky },
                    .. states.Map((held, col) => Cell(Label(held.Name, StyleRole.Header, TypeRole.Label), held.Key, held.Name, 0, col + 1, PhysicalAxis.Horizontal)),
                ])) : None;
            AccessibilityProperties scroll = new() { Label = Accessibility.Label.IfNone(nameof(Catalog)) };
            return new Scroll(PhysicalAxis.Horizontal, new Flex(PhysicalAxis.Vertical, [
                .. heading.ToSeq(), .. Headers ? Seq(Divider(PhysicalAxis.Vertical)) : [],
                new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, tiers.Map(TierRow)) { Gap = Gap.Group, Width = Sizing.Fill }) { Accessibility = scroll }.Grown(),
            ]) {
                Accessibility = scroll with {
                    Role = AccessibilityRole.Grid,
                    Grid = new AccessibilityGrid { RowCount = tiers.Count + offset, ColumnCount = states.Count + offset },
                },
            }.Grown()) { Key = Slots.Grid, Accessibility = scroll }.Grown();

            (Exhibit Entry, Option<View> Section, Seq<View> Captions) Decorate(Exhibit entry, Exhibit? prior)
                => (entry, entry.Item.Section.Filter(_ => Headers && entry.Item.Section != (prior?.Item.Section ?? None))
                    .Map<View>(name => Label(name, StyleRole.Section, TypeRole.Label) with {
                        Key = Slots.Fragment.Under(entry.Key),
                        Accessibility = new() { Role = AccessibilityRole.Heading, Label = name },
                    }), Headers ? [new Flex(PhysicalAxis.Horizontal, [
                        .. entry.Item.Icon.Map<View>(static icon => new Glyph(icon)).ToSeq(),
                        Label(entry.Item.Name, StyleRole.Caption, TypeRole.Label),
                        .. entry.Item.Note.Map<View>(note => Label(note, StyleRole.Quiet, TypeRole.Note)).ToSeq(),
                    ]) { Align = UnitPoint.Center }] : []);

            Text Label(string value, StyleRole style, TypeRole type)
                => new(asked.Marked(value, culture)) { Role = type, MaxLines = 1, Style = new(style) };

            Grid Row(Key key, int row, ElementStyle style, Seq<View> cells, Option<string> label = default)
                => new(tracks, [cells]) {
                    Key = key,
                    Style = style,
                    BoxSizing = fill,
                    Accessibility = new() { Role = AccessibilityRole.Row, Label = label, Grid = new AccessibilityGrid { RowIndex = row } },
                };

            View Cell(View view, Key key, string label, int row, int column, Option<PhysicalAxis> header = default)
                => view with {
                    Key = key,
                    BoxSizing = header == Some(PhysicalAxis.Vertical) ? sticky : fill,
                    Accessibility = new() {
                        Role = AccessibilityRole.GridCell,
                        Label = label,
                        Grid = new AccessibilityGrid { RowIndex = row, ColumnIndex = column, HeaderAxis = header },
                    },
                };

            View TierRow((Tier Value, Key Key, string Name) tier, int index) {
                int row = index + offset;
                StyleSheet rules = context.Theme.Tiered(tier.Value).Surface.Map(_ => context.Theme.Over(tier.Value, None))
                    .Map(colors => new StyleSheet([(tier.Value.Role, new ViewStyle {
                        Fills = Seq<Paint>(new ColorValue.Fixed(colors.Ground) { Alpha = colors.Opacity }),
                    })])).IfNone(StyleSheet.Empty);
                return Row(tier.Key, row, ElementStyle.None with { Rules = rules }, [
                    .. Headers ? [Cell(Label(tier.Name, StyleRole.Header, TypeRole.Heading), Slots.Grid, tier.Name, row, 0, PhysicalAxis.Vertical)] : Seq<View>(),
                    .. states.Map((state, column) => Cell(new Flex(PhysicalAxis.Vertical, specimens.Bind(specimen =>
                        specimen.Section.ToSeq().Add(Sample(specimen.Entry, specimen.Captions, tier.Value, state.Value)))) {
                        Style = Appearance(state.Value) with { Role = tier.Value.Role },
                    }, state.Key, string.Create(culture, $"{tier.Name} {state.Name}"), row, column + offset)),
                ], tier.Name);
            }

            View Sample(Exhibit exhibit, Seq<View> captions, Tier tier, StyleState state)
                => new Flex(PhysicalAxis.Vertical, captions.Add(Presented(exhibit.Content(tier, state), state, width))) {
                    Key = exhibit.Key,
                    Gap = Gap.Row,
                    BoxSizing = fill,
                    Accessibility = new() { Role = AccessibilityRole.Group, Label = exhibit.Item.Name, Help = exhibit.Item.Note },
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
        View Opened(View child) => Presented(child.Styled(Appearance(state)), state, None);
        Seq<Span> Spans(Seq<Span> spans) => spans.Map(span => span with { States = span.States.TryAdd(state) });

        View prepared = state == StyleState.Rest && width.IsNone ? view : view switch {
            Component component => new Adaptive(context => Marked(component.Build(context with { Width = width.IfNone(() => context.Width) }))) {
                Key = component.Key,
                BoxSizing = component.BoxSizing,
                Style = component.Style,
                Behavior = component.Behavior,
                Entrance = component.Entrance,
                StaysWhileHeld = component.StaysWhileHeld,
                Accessibility = component.Accessibility,
            },
            Opening opening => opening with {
                Owner = Marked(opening.Owner),
                Opened = new Lazy<View>(() => Opened(opening.Opened.Value)),
                Matching = opening.Matching.Map<Func<string, Option<View>>>(match => text => match(text).Map(Opened)),
            },
            Text text when force => text with { Spans = Spans(text.Spans) },
            Mark { Figure: Figure.Label label } mark when force => mark with { Figure = label with { Spans = Spans(label.Spans) } },
            Flex or Grid or List or Scroll or Layers or Arranged or Fitted or Overflowing or Plotted or Mark or Text or Glyph or Image or Native or Canvas => view.Mapped(Marked),
        };
        return force ? prepared.WithState(state) : prepared;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewChildren {
    extension(View view) {
        internal View Mapped(Func<View, View> change)
            => view switch {
                View.Flex flex => flex with { Views = flex.Views.Map(change).Strict() },
                View.Grid grid => grid with { Rows = grid.Rows.Map(row => row.Map(change).Strict()).Strict() },
                View.List list => list with { Element = key => change(list.Element(key)) },
                View.Scroll scroll => scroll with { Content = change(scroll.Content) },
                View.Layers layers => layers with { Views = layers.Views.Map(change).Strict() },
                View.Arranged arranged => arranged with { Views = arranged.Views.Map(change).Strict() },
                View.Fitted fitted => fitted with { First = change(fitted.First), Others = fitted.Others.Map(change).Strict() },
                View.Overflowing overflowing => overflowing with { Views = overflowing.Views.Map(change).Strict(), Rest = hidden => change(overflowing.Rest(hidden)) },
                View.Opening opening => opening with { Owner = change(opening.Owner) },
                View.Plotted plotted => plotted with {
                    Views = plotted.Views.Map(placed => placed with { View = change(placed.View) }).Strict(),
                    Crosshair = plotted.Crosshair.Map<Func<Nearest, View>>(draw => nearest => change(draw(nearest))),
                },
                View.Mark or View.Text or View.Glyph or View.Image or View.Native or View.Canvas or View.Component => view,
            };
    }
}
