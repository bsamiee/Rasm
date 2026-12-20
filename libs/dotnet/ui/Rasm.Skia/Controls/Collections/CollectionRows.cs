using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial record CollectionView<T> where T : notnull {
    private View Listed(Projection projection, Context context, Arrangement.List list) {
        Part.Choose choose = Chooser(projection) with {
            Reveal = list.ScrollChosenIntoView,
            Toggles = list.ExpandSelection,
            Highlighted = toHashSet(Hover.ToSeq()),
        };
        float extent = (list.RowHeight.Definite(context.Theme) || list.Thumbnail.Bind(thumb => thumb.Height.Definite(context.Theme))).IfNone(context.Theme.Control);
        float Estimate(Key key) => projection.ByKey.Find(key).Filter(entry => Opened(entry.Row.Key))
            .Map(entry => extent + entry.Row.Item.Face.Body.Count * context.Theme.Control * 2f).IfNone(extent);
        View Row(OutlineRow<(T Item, Item<T> Face)> row, bool separated = false) => Element(context, row, Held([row.Item.Item]), list, separated);
        View At(Key key, Option<Key> last, Func<View, Key, View> decorate)
            => projection.ByKey.Find(key).Map(entry => decorate(Row(entry.Row, list.Separators && Some(key) != last), key)).IfNone(static () => new Layers());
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
        bool fixedRows = list.RowHeight.Stretches;
        View scroll = !fixedRows && Added.IsNone && projection.Flat
            ? Viewport(Window(choose.Listed(PhysicalAxis.Vertical, key => At(key, projection.Keys.Last, static (view, _) => view)) with {
                Behavior = Transfers(choose) with { Part = Disabled ? None : Some<Part>(choose) },
                Spoken = Accessible.Derived with { Role = role },
            }))
            : choose.Drawn(member => Viewport(new Flex(PhysicalAxis.Vertical, projection.Sectioned(section => fixedRows
                ? new Flex(PhysicalAxis.Vertical, section.Map(row => Seq(member(Row(row), row.Key)))
                    .Intersperse(list.Separators ? Seq(Divider(PhysicalAxis.Vertical)) : []).Flatten()) {
                    Gap = Gap.Row,
                    BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Grow(Factor.Clamped(section.Count))),
                }
                : Window(new List(PhysicalAxis.Vertical, section.Map(static row => row.Key).Strict(), key =>
                    At(key, section.Last.Map(static row => row.Key), member)))) + Addition.ToSeq()) {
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

    private Flex Element(Context context, OutlineRow<(T Item, Item<T> Face)> row, Snapshot<T> held, Arrangement.List list, bool separated) {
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
        return new(PhysicalAxis.Vertical, line.Cons(
            (open ? Bodied(face, held, row.Key, Layout, Relaid, Pictures) : []) + (separated ? Seq(Divider(PhysicalAxis.Vertical)) : []))) {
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
            : [new View.Layers(Strip<T>.Horizontal(actions, held)) { Style = new(StyleRole.Actions) }];
}
