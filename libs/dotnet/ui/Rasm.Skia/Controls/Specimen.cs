using System.Diagnostics.Tracing;
using System.Globalization;
using System.Linq.Expressions;
using System.Numerics;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Controls.SourceCode;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Controls;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Specimen(
    bool Switch, double Amount, (double Low, double High) Span, UnitPoint At, UnitLine Line, UnitRect Region, Gear Gear,
    Option<double> Optional, HashSet<Gear> Gears, Unicolour Color, ColorRamp Ramp, ResponseCurve Curve, string Text,
    FileInfo File, LocalDate Date, Shortcut Chord, Seq<string> Items) {
    private static readonly Key s_root = new Key.Named(nameof(Specimen));

    [MethodShape]
    public static Specimen Default()
        => new(
            Switch: true,
            Amount: Fraction.Half,
            Span: (0.25d, 0.75d),
            At: UnitPoint.Center,
            Line: new UnitLine(UnitPoint.Start, UnitPoint.Center),
            Region: new UnitRect(UnitPoint.Start, UnitPoint.Center),
            Gear: Gear.Normal,
            Optional: Some((double)Fraction.Half),
            Gears: [Gear.Fine, Gear.Coarse],
            Color: Colourmaps.Viridis.Map(Fraction.Half),
            Ramp: new ColorRamp.Mapped(Colourmaps.Viridis),
            Curve: ResponseCurve.Identity,
            Text: nameof(Specimen),
            File: new FileInfo(typeof(Specimen).Assembly.Location switch {
                { Length: > 0 } location => location,
                _ => Environment.ProcessPath ?? Path.Join(AppContext.BaseDirectory, nameof(Specimen)),
            }),
            Date: NodaConstants.UnixEpoch.InUtc().Date,
            Chord: new Shortcut.Pressed(ConsoleKey.K),
            Items: toSeq(CultureInfo.InvariantCulture.DateTimeFormat.DayNames));

    public double Reading => Span.High - Span.Low;

    public static Seq<Exhibit> Exhibits(Snapshot<Specimen> state) {
        Bound<T> Bind<T>(Expression<Func<Specimen, T>> member) where T : notnull => Property.Of(member).In(state);
        static Key Named(string item) => new Key.Named(item);
        static View Caption(string item) => new View.Text(item);
        static Bound<T> Held<T>(string name, T value) where T : notnull => Bound.ReadOnly(Scoped(name), name, value);
        static IO<Unit> Refused(Key key) => IO.fail<Unit>(Fault.Of(EditingReason.ReadOnly, key));

        Seq<Group<Specimen>> groups = Group.Derived<Specimen>();
        Seq<Row<Specimen>> rows = groups.Bind(static group => group.Rows).Strict();
        Bound<Seq<string>> tokens = Bind(static specimen => specimen.Items);
        Seq<string> lines = tokens.Value.IfNone([]);
        Seq<string> items = lines.Distinct().Strict();
        Seq<Key> keys = items.Map(Named).Strict();
        Content<Seq<string>>.Ready ready = new(items);
        Bound<Selection> chosen = Held(nameof(Selection), (Selection)new Selection.One(keys.Head));
        Bound<Key> opened = Bound.Reading(Scoped(nameof(Tabs)), nameof(Tabs), keys.Head);
        Part.Navigate navigation = new(Held<PlotPlane>(nameof(Part.Navigate), PlotPlane.Cartesian.Unit));
        Seq<Unicolour> swatches = Fraction.Partition(5).Map(static at => Colourmaps.Viridis.Map(at)).Strict();
        HashMap<string, (float Position, Item<string> Face)> samples = toHashMap(items.Zip(TrackPartition.Equal(items.Count).Spans,
            static (name, span) => {
                float position = float.Lerp(span.Start, span.End, (float)Fraction.Half);
                return (name, (position, new Item<string>(name) { Note = name }.Styled(picture: new ItemPicture.Drawn(ColorPicker.Patch(Colourmaps.Viridis.Map(position))))));
            }));
        Item<string> Face(string name) => samples[name].Face;
        Seq<Destination> crumbs = items.Map(static item => new Destination(Named(item), new Item<Key>(item))).Strict();
        Seq<Destination> pages = items.Map(static item => new Destination(Named(item), new Item<Key>(item), () => Caption(item))).Strict();

        CollectionView<string> collection = new(tokens with { Value = tokens.Value.Map(_ => items) }, Face, Named) { Chosen = chosen, Numbered = true };
        Toolbar<Specimen> strip = new(rows, state) { Axis = PhysicalAxis.Horizontal };
        Group<Specimen> sentence = new Group<Specimen>(Row.Of<Specimen, string>(static held => held.Text), Row.Of<Specimen, double>(static held => held.Amount))
            .Styled(arrangement: new Arrangement.Sentence { Separator = state.Format.Culture.TextInfo.ListSeparator + " " });
        Seq<ComparisonMode> modes = [
            new ComparisonMode.SideBySide(), new ComparisonMode.Wipe(Held(nameof(ComparisonMode.Wipe), Fraction.Half)),
            new ComparisonMode.Difference(), new ComparisonMode.Slices(),
        ];
        CodeView code = new(lines);
        Waits waits = new();

        return [
            .. Section(nameof(Forms), [
                new Form<Specimen>(state, groups) { Layout = new SessionLayout(Scoped(nameof(Form<>))) },
                new ToolPanel<Specimen>(new Interface<Specimen>(new Tool<Specimen>(nameof(Specimen), sentence)), state, Held(nameof(ToolPanel<>), s_root)),
                new EdgeHandle(Held(nameof(EdgeHandle), PanelState.Docked), Side.Near),
                new Notices(items.Map(static item => new Toast(item)).Map(toast => (Named(toast.Text), toast, toast.Lifetime(waits))), Refused),
            ], [
                Show(new Form<Specimen>(state, sentence) { Layout = new SessionLayout(Scoped(nameof(Arrangement.Sentence))) }, nameof(Arrangement.Sentence)),
            ]),
            .. Section(nameof(Fields), [
                new TokenField<string>(tokens),
                new PickerField<string>(Held(nameof(PickerField<>), items.Head), _ => IO.pure(items.Head)) { Placeholder = nameof(PickerField<>) },
                new SegmentTrack(items.Map(static (item, index) => new TrackSegment(Named(item), item, index + 1f))) { Label = nameof(SegmentTrack) },
            ], [
                .. Editors(static held => held.Switch, static (bound, kind) => new Toggle(bound) { Kind = kind, Content = [Caption(Item.Of(kind).Name)] },
                    ControlKind.Check, ControlKind.Momentary, ControlKind.Button),
                .. Editors(static held => held.Amount, static (bound, kind) =>
                    new Slider<double>(bound) { Kind = kind },
                    ControlKind.Dial, ControlKind.Scrub, ControlKind.Stepper, ControlKind.Meter, ControlKind.Text),
                .. toSeq(CaptionPlace.Items).Map(place => Show(new Slider<double>(Bind(static held => held.Amount)).Styled(new SliderStyle {
                    Caption = place, MarksDefault = true, Band = AxisRange.Validated(0.25f, 0.75f).ToOption(),
                }), Item.Of(place).Name)),
                .. Editors(static held => held.Color, (bound, kind) => new ColorPicker(bound) { Kind = kind, Swatches = swatches }, ControlKind.Wheel, ControlKind.Swatches),
                .. Editors(static held => held.Gear, static (bound, kind) => new ChoiceField<Gear>(new Chosen<Gear>.One(bound)) { Kind = kind },
                    ControlKind.Menu, ControlKind.Text, ControlKind.Radio, ControlKind.Radial),
                .. Editors(static held => held.Text, static (bound, kind) => new TextField(bound) { Kind = kind, Clears = kind == ControlKind.Search },
                    ControlKind.Paragraph, ControlKind.Search, ControlKind.Secret, ControlKind.Code),
                Show(new TextField(Bind(static held => held.Text)) { Kind = ControlKind.Search, Collapses = true }, nameof(TextField.Collapses)),
                .. Editors(static held => held.Reading, (bound, kind) => new Readout<double>(bound) {
                    Kind = kind,
                    Prior = state.Targets.Head.Map(static held => held.Span.Low),
                    Polarity = Polarity.Positive,
                    Trend = state.Targets.Head.Map(static held => Seq(held.Span.Low, held.Span.High, held.Amount, held.Reading)),
                }, ControlKind.Meter, ControlKind.Gauge, ControlKind.Stat, ControlKind.Spark),
                Show(new View.Flex(PhysicalAxis.Horizontal, Seq<Content<string>>(new Content<string>.Pending(), new Content<string>.Ready(nameof(Specimen)),
                    new Content<string>.Empty(nameof(Specimen)), new Content<string>.Failed(Fault.Of(SkiaReason.Refused, nameof(Specimen))))
                    .Map(static content => content.Drawn(Caption))) { Wraps = true }, title: nameof(Content<>)),
                Show(new View.Flex(PhysicalAxis.Horizontal, Seq<Progress>(new Progress.Waiting(), new Progress.Running(None),
                    new Progress.Running(Some((Done: 1L, Total: 2L))), new Progress.Done(), new Progress.Failed(Fault.Of(SkiaReason.Refused, nameof(Specimen))))
                    .Bind(static progress => Seq(ValueTrack.Bar, ValueTrack.Ring).Map(track => (View)new ProgressIndicator(progress) { Track = track }))) {
                    Wraps = true,
                }, title: nameof(ProgressIndicator)),
            ]),
            .. Section(nameof(Commands), [strip, new Menu<Specimen>(rows, state)], [
                Show(strip with { Labels = LabelPresentation.Synchronized }, Item.Of(LabelPresentation.Synchronized).Name),
            ]),
            .. Section(nameof(Collections), [
                new Disclosure(nameof(Disclosure), Held(nameof(Disclosure), value: true), static () => Caption(nameof(Disclosure))),
                new Accordion(pages, Held(nameof(Accordion), toHashSet(keys.Head.ToSeq()))) { Exclusive = true },
                new Table<string>(ready, Named, [new Column<string>(Scoped(nameof(Table<>)), nameof(Table<>)) { Text = Some<Func<string, string>>(identity) }]) {
                    Chosen = chosen,
                    Numbered = true,
                },
                new Tabs(crumbs, opened),
                new Steps(pages, opened, Refused(s_root)),
                new Breadcrumbs(crumbs, Refused),
                new Split(PhysicalAxis.Horizontal, items.Map(Caption), Held(nameof(Split), items.Map(static _ => Factor.Unit))),
                new Log(toSeq(items.Zip(Enum.GetValues<EventLevel>().Repeat(), static (item, level) => new LogEntry(Named(item), NodaConstants.UnixEpoch, level, item)))) { Chosen = chosen },
                new Board<string>(items, Face, Named, Gap.Margin) { Chosen = chosen },
            ], [
                .. Seq(collection.Arrangement, new Arrangement.Outline(), new Arrangement.Gallery(), new Arrangement.Icons(),
                    new Arrangement.Sheets(SKMatrix.Identity, new StyleLength { Controls = 1f }, Factor.Unit, Limits.Open) { Callout = Side.Far },
                    new Arrangement.Line(), new Arrangement.Table(), new Arrangement.Tabs())
                    .Map(arrangement => Show(collection with { Arrangement = arrangement }, arrangement.GetType().Name)),
                Show(collection with { Arrangement = new Arrangement.Frames() }, nameof(Arrangement.Frames)),
                .. modes.Map(mode => Show(collection with { Arrangement = new Arrangement.Frames(), Compared = new ImageComparison { Shown = mode } },
                    mode.GetType().Name, nameof(Arrangement.Frames), [nameof(CollectionView<>)])),
            ]),
            .. Section(nameof(Images), [new ImageView(new Content<ImageSource>.Pending()) { Caption = nameof(ImageView) }], modes.Map(mode => Show(
                new ImageComparison(items.Take(3).Map(item => new ComparedPicture(new ItemPicture.Drawn(ColorPicker.Patch(Colourmaps.Viridis.Map(samples[item].Position)))) { Name = item })) { Shown = mode },
                mode.GetType().Name))),
            .. Section(nameof(Sequences), [
                new SeriesViewer<string>(navigation, [new Series<string>(Scoped(nameof(SeriesViewer<>)), nameof(SeriesViewer<>), ready, Caption) {
                    At = Some<Func<string, Vector2>>(item => new Vector2(samples[item].Position, Fraction.Half)),
                }], Named) { Chosen = chosen },
                Timeline.ReadOnly(Scoped(nameof(Timeline<>)), nameof(Timeline<>), PlotPlane.Track.Unit(PhysicalAxis.Horizontal),
                    items, Named, item => new Cue.Point(samples[item].Position)) with { Chosen = chosen },
            ]),
            .. Section(nameof(SourceCode), [
                code with { Chosen = Held<Selection>(nameof(CodeView), new Selection.One(lines.Head.Map(static _ => CodeView.LineKey(0)))) },
                new Diff(code, code with { Lines = lines.Rev() }, [(System.Range.All, System.Range.All)]),
                new DocumentView(string.Join('\n', lines.Map(static item => $"- {item}"))),
            ]),
        ];

        static Seq<Exhibit> Section(string section, Seq<View> controls, Seq<Exhibit> variants = default)
            => (controls.Map(static control => Show(control)) + variants)
                .Map(exhibit => exhibit with { Key = exhibit.Key.Under(Scoped(section)), Item = exhibit.Item with { Section = StateShape.Worded(section) } });

        Seq<Exhibit> Editors<T>(Expression<Func<Specimen, T>> field, Func<Bound<T>, ControlKind, View> draw, params Seq<ControlKind> kinds) where T : notnull {
            Bound<T> value = Bind(field);
            return kinds.Map(kind => Show(draw(value, kind), Item.Of(kind).Name));
        }

        static Exhibit Show(View content, Option<string> variant = default, Option<string> title = default, Seq<string> terms = default) {
            string name = title.IfNone(() => content.GetType().Name.Split('`', 2)[0]);
            Key key = Named(name);
            return new(variant.Map(kind => Named(kind).Under(key)).IfNone(key),
                new Item<Key>(StateShape.Worded(name)) { Note = variant.Map(StateShape.Worded), Terms = terms }, content);
        }
    }

    private static Key Scoped(string name) => new Key.Named(name).Under(s_root);
}
