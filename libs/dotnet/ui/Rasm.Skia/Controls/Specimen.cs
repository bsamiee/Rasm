using System.Diagnostics.Tracing;
using System.Globalization;
using System.Linq.Expressions;
using System.Numerics;
using NodaTime;
using Rasm.Editing;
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
using Rasm.Skia.Graph;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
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
    Option<double> Optional, HashSet<Gear> Gears, Unicolour Color, ColorRamp Ramp, ToneCurve Curve, string Text,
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
            Curve: ToneCurve.Identity,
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
                return (name, (position, new Item<string>(name) {
                    Note = name,
                    Picture = new ItemPicture.Drawn(ColorPicker.Patch(Colourmaps.Viridis.Map(position))),
                }));
            }));
        Item<string> Face(string name) => samples[name].Face;
        static Item<Key> Tab(Key key) => new(key.Identifier);

        CollectionView<string> collection = new(tokens with { Value = tokens.Value.Map(_ => items) }, Face, Named) { Chosen = chosen, Numbered = true };
        Toolbar<Specimen> strip = new(rows, state) { Axis = PhysicalAxis.Horizontal };
        Group<Specimen> sentence = new(Row.Of<Specimen, string>(static held => held.Text), Row.Of<Specimen, double>(static held => held.Amount)) {
            Arrangement = new Arrangement.Sentence { Separator = state.Format.Culture.TextInfo.ListSeparator + " " },
        };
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
                new PickerField<string>(Held(nameof(PickerField<>), items.Head), _ => IO.pure(items.Head)) { EmptyText = nameof(PickerField<>) },
                new SegmentTrack(items.Map(static (item, index) => new TrackSegment(Named(item), item, index + 1f))) { Label = nameof(SegmentTrack) },
            ], [
                .. Editors(static held => held.Switch, static (bound, form) => new Toggle(bound) { Form = form, Content = [Caption(Item.Of(form).Name)] },
                    ControlForm.Check, ControlForm.Momentary, ControlForm.Button),
                .. Editors(static held => held.Amount, static (bound, form) =>
                    form == ControlForm.Dial ? new Dial<double>(bound) : new Slider<double>(bound) { Form = form },
                    ControlForm.Dial, ControlForm.Scrub, ControlForm.Stepper, ControlForm.Meter),
                .. Editors(static held => held.Color, (bound, form) => new ColorPicker(bound) { Form = form, Swatches = swatches }, ControlForm.Wheel, ControlForm.Swatches),
                .. Editors(static held => held.Gear, static (bound, form) => new ChoiceField<Gear>(new Chosen<Gear>.One(bound)) { Form = form },
                    ControlForm.Menu, ControlForm.Radio, ControlForm.Ring),
                .. Editors(static held => held.Text, static (bound, form) => new TextField(bound) { Form = form, Clears = form == ControlForm.Search },
                    ControlForm.Paragraph, ControlForm.Search, ControlForm.Secret, ControlForm.Code),
                .. Editors(static held => held.Reading, (bound, form) => new Readout<double>(bound) {
                    Form = form,
                    Prior = state.Targets.Head.Map(static held => held.Span.Low),
                    Polarity = Polarity.Positive,
                    Trend = state.Targets.Head.Map(static held => Seq(held.Span.Low, held.Span.High, held.Amount, held.Reading)),
                }, ControlForm.Meter, ControlForm.Gauge, ControlForm.Stat, ControlForm.Spark),
                Show(new View.Flex(PhysicalAxis.Horizontal, Seq<Content<string>>(new Content<string>.Pending(), new Content<string>.Ready(nameof(Specimen)),
                    new Content<string>.Empty(nameof(Specimen)), new Content<string>.Failed(Fault.Of(SkiaReason.Refused, nameof(Specimen))))
                    .Map(static content => content.Drawn(Caption))) { Wraps = true }, title: nameof(Content<>)),
                Show(new View.Flex(PhysicalAxis.Horizontal, Seq<Progress>(new Progress.Waiting(), new Progress.Running(None),
                    new Progress.Running(Some((Done: 1L, Total: 2L))), new Progress.Done(), new Progress.Failed(Fault.Of(SkiaReason.Refused, nameof(Specimen))))
                    .Bind(static progress => Seq(ControlForm.Meter, ControlForm.Gauge).Map(form => (View)new ProgressIndicator(progress) { Form = form }))) {
                    Wraps = true,
                }, title: nameof(ProgressIndicator)),
            ]),
            .. Section(nameof(Commands), [strip, new Menu<Specimen>(rows, state)], [
                Show(strip with { Labels = LabelPresentation.Synchronized }, Item.Of(LabelPresentation.Synchronized).Name),
            ]),
            .. Section(nameof(Collections), [
                new Disclosure(nameof(Disclosure), Held(nameof(Disclosure), value: true), Caption(nameof(Disclosure))),
                new Accordion(items.Map(static item => new AccordionSection(Named(item), item, Caption(item))), Held(nameof(Accordion), toHashSet(keys.Head.ToSeq()))) { Exclusive = true },
                new Table<string>(ready, Named, [new Column<string>(Scoped(nameof(Table<>)), nameof(Table<>)) { Text = Some<Func<string, string>>(identity) }]) {
                    Chosen = chosen,
                    Numbered = true,
                },
                new Tabs(keys, Tab, opened),
                new Steps(items.Map(static item => new Step(Named(item), item, Caption(item))), opened, Refused(s_root)),
                new Breadcrumbs(keys, Tab, Refused),
                new Split(PhysicalAxis.Horizontal, items.Map(Caption), Held(nameof(Split), items.Map(static _ => Factor.Unit))),
                new Log(toSeq(items.Zip(Enum.GetValues<EventLevel>().Repeat(), static (item, level) => new LogEntry(Named(item), NodaConstants.UnixEpoch, level, item)))) { Chosen = chosen },
                new Board<string>(items, Face, Named, Gap.Margin) { Chosen = chosen },
            ], [
                .. Seq(collection.Arrangement, new Arrangement.Outline(), new Arrangement.Gallery(), new Arrangement.Icons(),
                    new Arrangement.Sheets(SKMatrix.Identity, new StyleLength { Controls = 1f }, Factor.Unit, Limits.Open) { Callout = Side.Far },
                    new Arrangement.Line(), new Arrangement.Table(), new Arrangement.Tabs())
                    .Map(arrangement => Show(collection with { Arrangement = arrangement }, arrangement.GetType().Name)),
                .. Seq(collection.Composition, new FrameComposition.Slices(), new FrameComposition.Wipe(Held(nameof(FrameComposition.Wipe), Fraction.Half)),
                    new FrameComposition.Difference()).Map(composition => Show(collection with { Arrangement = new Arrangement.Frames(), Composition = composition },
                        composition.GetType().Name, nameof(Arrangement.Frames), [nameof(CollectionView<>)])),
            ]),
            .. Section(nameof(Images), [new ImageView(new Content<ImageSource>.Pending()) { Caption = nameof(ImageView) }]),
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
            .. Section(nameof(Graph), [
                new NodeGraph(items.Map(static item => new GraphNode(Named(item), item)), Vector2.One, navigation) { Chosen = chosen },
            ]),
        ];

        static Seq<Exhibit> Section(string section, Seq<View> controls, Seq<Exhibit> variants = default)
            => (controls.Map(static control => Show(control)) + variants)
                .Map(exhibit => exhibit with { Key = exhibit.Key.Under(Scoped(section)), Item = exhibit.Item with { Section = StateShape.Worded(section) } });

        Seq<Exhibit> Editors<T>(Expression<Func<Specimen, T>> field, Func<Bound<T>, ControlForm, View> draw, params Seq<ControlForm> forms) where T : notnull {
            Bound<T> value = Bind(field);
            return forms.Map(form => Show(draw(value, form), Item.Of(form).Name));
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
