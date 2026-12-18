using System.Globalization;
using System.Numerics;
using Darkroom.Looks;
using Darkroom.Queue;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI;
using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rhino;
using SkiaSharp;
using UnitsNet.Units;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class Slider {
    public static readonly Slider Tone = new(12f, 18f, Fraction.Create(0.145f), Fraction.Create(0.55f), PhysicalAxis.Vertical);
    public static readonly Slider Strength = new(8f, 12f, Fraction.Create(0.145f), Fraction.Create(0.67f), PhysicalAxis.Vertical);
    public static readonly Slider Setting = new(2f, 12f, Fraction.Create(0.31f), Fraction.Create(0.67f), PhysicalAxis.Horizontal);

    public float Depth { get; }
    public float Thumb { get; }
    public Fraction Bed { get; }
    public Fraction Span { get; }
    public PhysicalAxis Axis { get; }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class EffectRows {
    internal static SKSizeI PatchSize { get; } = new(66, 36);

    private static readonly Notation.Number s_stops = PicturePart.Stops with { Decimals = 2 };

    private static readonly Property<DarkroomState, float> s_contrast =
        LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade state) => state.Amount)) with {
            Name = DarkroomWords.Write(LocalText.Culture, "Picture.Contrast"),
        };

    // --- [LOOKS]

    private static IO<Unit> Saved(DarkroomState room, LookDraft draft) {
        Looks.Look.Stack look = new(Guid.CreateVersion7(), draft.Name, draft.Place, room.Stack);
        LookEdit.Saved save = new(look);
        string name = DarkroomWords.Undo(save, room.Looks, LocalText.Culture);
        return LookLibrary.Edit(room.Document, save, name) >> DarkroomState.Write(room.Document, static view => view with { Naming = None });
    }

    public static Seq<Group<DarkroomState>> Groups { get; } = [
        new() {
            Content = static (snapshot, _, _, query) => snapshot.Targets.Head.ToSeq().Bind(room =>
                room.RenderingPreview ? Rendering(room, snapshot.Format.Culture) : query.Value.Match(
                    Some: text => Gallery(room, query, text),
                    None: static () => [])),
        },
    ];

    internal static View Picture(DarkroomState room, Form<DarkroomState> form, PhysicalAxis axis) {
        bool wide = axis == PhysicalAxis.Horizontal;
        bool overview = !wide && room.View.Open.IsEmpty;
        CultureInfo culture = form.State.Format.Culture;
        Seq<Effect> listed = Visible(room.Stack).Strict();
        View line = DarkroomInterface.Rule(PhysicalAxis.Horizontal);
        View space = new View.Layers().Stretched(PhysicalAxis.Horizontal);
        View Section(string name, params Seq<View> tail)
            => new View.Flex(PhysicalAxis.Vertical, line,
                new View.Flex(PhysicalAxis.Horizontal, Seq<View>(new View.Text(name) { Role = TypeRole.Heading }) + tail) {
                    Align = UnitPoint.Leading,
                    Gap = Gap.Inset,
                }.Stretched(PhysicalAxis.Horizontal)) { Gap = Gap.Row };
        View Tool<TTool>(string icon, string label, TTool tool) where TTool : PictureTool {
            View button = Form.Button(Row.Change<DarkroomState>(label, state => state with { View = DarkroomPanes.OpenTool(state, tool) }) with {
                Name = None,
                Help = label,
                Icon = DarkroomPanes.IconFor(icon),
            }, form.State);
            return room.View.Held<TTool>().IsSome ? button.WithState(StyleState.Chosen) : button;
        }

        Bound<float> light = LightPoint.Light.In(form.State);
        Seq<View> tone = [
            .. Some(room).Filter(_ => overview).Map(_ => Section(DarkroomWords.Write(LocalText.Culture, "Picture.Tone"), [
                space,
                .. room.Picture.Levels.Map(levels => (View)new View.Text(room.View.Probe
                    .Map(at => form.State.Format.Write(s_stops, at)).IfNone(() => DarkroomWords.Write(culture, "Picture.Clipped",
                        ("percent", double.Round(100d * (float)levels.Burnt, 1, MidpointRounding.ToEven))))) { Role = TypeRole.Note }).ToSeq(),
                Tool("Levels", DarkroomWords.Write(LocalText.Culture, "Rail.Stops"), new PictureTool.Stops()),
                Tool("Aim", DarkroomWords.Write(LocalText.Culture, "Rail.Light"), new PictureTool.Light()),
            ])).ToSeq(),
            .. room.Picture.Levels.Filter(_ => overview).Map(levels => (View)(DarkroomStrip.Histogram(levels, light,
                static (range, samples) => new Figure.Bars(range, samples) { Width = Fraction.Create(0.8f) }, room.View.Probe) with {
                Hovered = Some<Func<Option<Vector2>, IO<Unit>>>(at => DarkroomState.Write(room.Document,
                    view => view with { Probe = at.Map(static point => point.X) })),
                Behavior = Behavior.None with { Help = new View.Text(DarkroomWords.Write(LocalText.Culture, "Picture.Graph")) },
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill with { Limits = s_graph }),
            })).ToSeq(),
            Tone(LightPoint.Light, s_stops, (-4d, 4d), 0.01d),
            Tone(LightPoint.Kelvin, new Notation.Physical(TemperatureUnit.Kelvin), (2500d, 10500d), 1d),
            Tone(s_contrast, Scale.Percent.Notation, (0.7d, 1.5d), Scale.Percent.Step),
        ];
        string add = DarkroomWords.Write(LocalText.Culture, listed.IsEmpty ? "Picture.First" : "Picture.AddEffect");
        Command<DarkroomState> plus = DarkroomInterface.Find with { Name = add, Icon = DarkroomPanes.IconFor("Add") };
        View effects = Section(DarkroomWords.Write(LocalText.Culture, "Picture.Effects"), [
            new View.Text(listed.Count.ToString(culture)) { Role = TypeRole.Note }, space,
            .. Some(room).Filter(static state => !state.Stack.Effects.IsEmpty && !state.Walking)
                .Map(_ => Tool("Layers", DarkroomWords.Write(LocalText.Culture, "Picture.Layers"), new PictureTool.Layers())).ToSeq(),
            Form.Button(plus with { Name = None, Help = add }, form.State),
        ]);
        View Detail(Effect effect) {
            string detail = DarkroomWords.Write(culture, effect.On ? "Picture.Detail" : "Picture.Inactive");
            Form<DarkroomState> fields = form with {
                Key = DarkroomInterface.KeyOf(effect.Id),
                Groups = effect.Read(new Settings(Some(room))).Map(group =>
                    group.Under<DarkroomState>(state => state.Stack.Find(effect.Id), static (state, held) =>
                        state.Stack.Applied(new EffectEdit.Replace(held)).Map(stack => state with { Stack = stack }))),
            };
            return wide ? Docked(effect, fields) : new View.Flex(PhysicalAxis.Vertical, [
                .. effect.Kind.Strength.Map<View>(main => {
                    string test = DarkroomWords.Write(LocalText.Culture, "Picture.Test");
                    EffectScale scale = effect.Kind.Scale;
                    UnitPoint spot = Spot(room, effect);
                    Fin<EffectChain> stack = EffectChain.Validated(room.Stack.Effects.TakeWhile(held => held.Id != effect.Id).Add(effect));
                    return new View.Flex(PhysicalAxis.Horizontal,
                        new LivePicture(new ItemPicture.Live((room.Picture.SourceId, room.Picture.Revision, stack, scale, spot), size =>
                            RenderPicture.Patch(PictureCache.Of(room.Document), room, stack, scale, spot, size))) {
                            Key = new Key.Named(nameof(Detail)).Under(DarkroomInterface.KeyOf(effect.Id)),
                            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(PatchSize.Width), DarkroomInterface.Fixed(PatchSize.Height)),
                            Style = new(None) { Opacity = effect.On ? Fraction.MaxValue : Fraction.Create(0.55f) },
                        },
                        new View.Flex(PhysicalAxis.Vertical, new View.Text(test),
                            new View.Text(detail) { Role = TypeRole.Note }) { Gap = Gap.Inner }) {
                        Behavior = Behavior.None with { Part = new Part.Press(_ => Test(room, effect, main.Key)) },
                        Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = test },
                        Align = UnitPoint.Leading, Gap = Gap.Group,
                    };
                }).ToSeq(),
                fields,
            ]) { Gap = Gap.Inner };
        }

        View Docked(Effect effect, Form<DarkroomState> fields) {
            string shut = DarkroomWords.Write(culture, "Picture.Shut");
            View close = Form.Button(Row.Run<DarkroomState>(shut,
                state => DarkroomState.Write(state.Document, view => view with { Open = view.Open.Filter(id => id != effect.Id) })) with {
                Name = None,
                Icon = DarkroomPanes.IconFor("Left"),
                Help = shut,
            }, form.State);
            int split = fields.Groups.TakeWhile(group => !group.Rows.Exists(row => row.Key == Some(s_mix.Key))).Count;
            Seq<View> columns = Seq(fields.Groups.Take(split), fields.Groups.Skip(split)).Filter(static groups => !groups.IsEmpty)
                .Map<View>(groups => fields with { Groups = groups, BoxSizing = new BoxSizing(Sizing.Fill with { Limits = s_setting }, Sizing.Content) });
            return ViewRows.Section(effect.Kind.Name, [new View.Scroll(PhysicalAxis.Horizontal,
                new View.Flex(PhysicalAxis.Horizontal, columns) { Style = ViewRows.Spacing(16f) }.Stretched(PhysicalAxis.Horizontal)).Stretched(PhysicalAxis.Horizontal)], close);
        }

        Arrangement.List rows = new() {
            ExpandSelection = true,
            ScrollChosenIntoView = true,
            Height = wide ? Sizing.Fill : Sizing.Content,
            RowHeight = wide ? s_docked : room.View.Open.IsEmpty ? s_shared : Sizing.Content,
        };
        View films = listed.IsEmpty ? Form.Button(plus, form.State) : Form.Button(Films(form.State, rows, wide ? None : Some(Detail)), form.State);
        View name = Title(room, form.State);
        Seq<Effect> below = listed.Rev().TakeWhile(effect => !room.View.Visible.Contains(DarkroomInterface.KeyOf(effect.Id))).Rev();
        Key target = (below.Head || listed.Head).Map(static effect => DarkroomInterface.KeyOf(effect.Id)).IfNone(new Key.Named(nameof(Title)));
        View footer = new View.Flex(PhysicalAxis.Horizontal,
            new Toggle(Property.Of(static (DarkroomState state) => state.View.Plain).In(form.State)) {
                Form = ControlForm.Momentary, Icon = DarkroomPanes.IconFor("Original"), Content = [new View.Text(DarkroomWords.Write(LocalText.Culture, "Picture.Original"))],
            },
            space,
            History(DarkroomWords.Write(LocalText.Culture, "Picture.Undo"), DarkroomPanes.IconFor("Undo"), static doc => UndoRecords.Undo(doc)),
            History(DarkroomWords.Write(LocalText.Culture, "Picture.Redo"), DarkroomPanes.IconFor("Redo"), static doc => UndoRecords.Redo(doc)),
            line with { BoxSizing = new BoxSizing(DarkroomInterface.Fixed(1f), DarkroomInterface.Fixed(16f)) },
            Form.Button(Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Picture.Save"), static state =>
                state with { View = state.View with { Naming = state.View.Naming || Some(LookDraft.Suggested(state)) } }) with {
                Icon = DarkroomPanes.IconFor("Save"),
                Help = DarkroomWords.Write(culture, "Picture.SaveLook"),
            }, form.State)) {
            Align = UnitPoint.Leading, Gap = Gap.Float, BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(48f)),
        };
        Seq<View> content = wide
            ? [new View.Scroll(PhysicalAxis.Horizontal, new View.Flex(PhysicalAxis.Horizontal,
                Column([name, .. tone], DarkroomInterface.Fixed(245f)),
                Column([effects, films], DarkroomInterface.Fixed(260f)),
                Column(room.View.Open.Choose(room.Stack.Find).Map(Detail), Sizing.Fill with { Limits = s_detail })) {
                Style = ViewRows.Spacing(22f),
            }.Grown()).Grown()]
            : [
                new View.Scroll(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, [
                    .. room.View.Naming.IsSome ? Seq(name) : overview ? Seq<View>(Identity(room, name)) : [],
                    .. tone, effects, films,
                ]) { Gap = Gap.Row }.Stretched(PhysicalAxis.Horizontal)).Grown(),
                .. Some(room.View).Filter(view => view.Open.IsEmpty && !view.Visible.IsEmpty && listed.Count > view.Visible.Count)
                    .Map(_ => Form.Button(Row.Run<DarkroomState>(below.IsEmpty
                        ? DarkroomWords.Write(culture, "Picture.Top")
                        : DarkroomWords.Write(culture, "Picture.More", ("count", below.Count)),
                        state => DarkroomPanel.Interface.Show(state.Document).Bind(shown => shown.Session.Show(current => current with { Focused = target }))),
                        form.State)).ToSeq(),
            ];
        return new View.Flex(PhysicalAxis.Vertical, [.. content, line, footer]) { Gap = Gap.Row }.Grown();

        View Column(Seq<View> children, Sizing width)
            => new View.Scroll(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, children) { Gap = Gap.Row }.Stretched(PhysicalAxis.Horizontal)) {
                BoxSizing = new BoxSizing(width, Sizing.Fill),
            };

        View History(string label, Option<Icon> icon, Func<RhinoDoc, IO<Unit>> run)
            => Form.Button(Row.Run<DarkroomState>(label, state => run(state.Document)) with { Icon = icon, Name = None, Help = label }, form.State);

        View Tone<T>(Property<DarkroomState, T> property, Notation notation, (double Low, double High) range, double step) where T : notnull, INumber<T>
            => Form.Button(Samples(property) with {
                Control = new FieldForm<T>.Drawn(bound => {
                    Scale scale = bound.Domain is Domain<T>.Measured measured ? measured.Scale : Scale.Free;
                    Scale shown = scale with {
                        Notation = notation,
                        Curve = new ScaleCurve.Linear(),
                        Usual = range,
                        Step = step,
                        Whole = notation == Scale.Percent.Notation ? Some(1d) : scale.Whole,
                        Landmarks = toSeq(Range(1, 7)).Map(index => range.Low + index * (range.High - range.Low) / 8d)
                            .Map(at => new Landmark(at, form.State.Format.Write(notation, at))).Strict(),
                    };
                    return Track(bound with { Domain = new Domain<T>.Measured(shown) }, Slider.Tone, [new View.Text(bound.Name)], bound.Default.Map(double.CreateChecked));
                }),
            }, form.State).Stretched(PhysicalAxis.Horizontal);
    }

    private static readonly Limits s_graph = new(Some<Metric>(new Metric.Points(54f)), Some<Metric>(new Metric.Points(85f)));
    private static readonly Limits s_setting = new(Some<Metric>(new Metric.Points(150f)), Some<Metric>(new Metric.Points(210f)));
    private static readonly Limits s_detail = new(Some<Metric>(new Metric.Points(410f)), None);
    private static readonly Sizing s_shared = Sizing.Content with { Limits = new(Some<Metric>(new Metric.Points(35f)), None) };
    private static readonly Sizing s_docked = DarkroomInterface.Fixed(38f);

    private static View Title(DarkroomState room, Snapshot<DarkroomState> snapshot) {
        CultureInfo culture = snapshot.Format.Culture;
        return room.View.Naming.Match<View>(
            Some: draft => {
                Bound<string> name = Row.Of(static (DarkroomState state) => state.View.Naming, static held => held.Name).Member.In(snapshot);
                return new View.Flex(PhysicalAxis.Vertical,
                    new TextField(name with {
                        Edited = edit => edit.Phase == EditPhase.Cancel
                            ? name.Edited(edit) >> DarkroomState.Write(room.Document, static view => view with { Naming = None })
                            : name.Edited(edit),
                    }) { Submitted = Some<Func<string, IO<Unit>>>(text => Saved(room, draft with { Name = text })) },
                    new View.Flex(PhysicalAxis.Horizontal,
                        Form.Button(Row.Choose<DarkroomState, LookPlace>(DarkroomWords.Place(draft.Place, culture), static state => state.Looks.SavePlaces,
                            static (state, place) => state with { View = state.View with { Naming = state.View.Naming.Map(held => held with { Place = place }) } }) with {
                            Face = static (_, place) => new Item<LookPlace>(DarkroomWords.Place(place, LocalText.Culture)),
                        }, snapshot),
                        Form.Button(Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Picture.Cancel"), static state =>
                            state with { View = state.View with { Naming = None } }), snapshot),
                        Form.Button(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Picture.Keep"), static state =>
                            state.View.Naming.ToFin(Fault.Of(DarkroomReason.Missing, nameof(LookDraft)))
                                .Map(held => Saved(state, held))) with { Emphasis = Emphasis.Primary }, snapshot)));
            },
            None: () => new View.Opening(new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(room.BaseLook.Map(static look => look.Name).IfNone(() => DarkroomWords.Write(LocalText.Culture, "Light.AsRendered"))) {
                    Role = TypeRole.Title, MaxLines = 1,
                },
                .. DarkroomPanes.IconFor("Down").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                .. Some(room).Filter(static state => state.LookChanged).Map<View>(static _ =>
                    new View.Text(DarkroomWords.Write(LocalText.Culture, "Picture.Changed")) { Role = TypeRole.Label }).ToSeq(),
            ]) { Align = UnitPoint.Leading }, new Lazy<View>(() => new Menu<DarkroomState>(room.Looks.Stacks.Map(look =>
                (Row<DarkroomState>)Row.Run<DarkroomState>(look.Name, state =>
                    LookLibrary.Apply(state.Document, look, DarkroomWords.AppliedLook(look.Name, culture)))), snapshot))) {
                Key = new Key.Named(nameof(Title)),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = DarkroomWords.Write(LocalText.Culture, "Picture.Choose") },
            });
    }

    private static View.Flex Identity(DarkroomState room, View title) {
        string cameras = DarkroomWords.Write(LocalText.Culture, "Picture.All");
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Flex(PhysicalAxis.Vertical, [
                title,
                new View.Text(DarkroomPanes.CameraName(room)) { Role = TypeRole.Label, MaxLines = 1 },
                .. room.Picture.Frame.Map<View>(frame => new View.Text(DarkroomWords.Write(LocalText.Culture, "Picture.Dimensions",
                    ("width", frame.Extent.Width), ("height", frame.Extent.Height))) { Role = TypeRole.Note }).ToSeq(),
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
            new ViewRows.Plan(room) {
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(98f), DarkroomInterface.Fixed(72f)),
                Behavior = Behavior.None with {
                    Part = new Part.Press(_ => DarkroomState.Write(room.Document, static view => view with { Wall = new WallState.Every(view.Wall.Seen) })),
                    Help = new View.Text(cameras),
                },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = cameras },
            }) { Align = UnitPoint.Leading };
    }

    // --- [BARS]

    private static readonly StyleRole s_bed = new();

    private static Bar<T> Track<T>(Bound<T> bound, Slider kind, Seq<View> label = default, Option<double> neutral = default,
        Option<Effect> effect = default, Seq<View> actions = default) where T : notnull {
        bool on = effect.ForAll(static held => held.On);
        float inset = (TrackHeight - kind.Depth) / (2f * TrackHeight);
        AxisRange band = AxisRange.Validated(inset, 1f - inset).ThrowIfFail();
        Material bed = on ? new Material.Solid(DarkroomInterface.Inked(kind.Bed))
            : new Material.Hatch(DarkroomInterface.Inked(Fraction.Create(0.23f)), Angle: 120f, Spacing: 4f, Width: 1f);
        ViewStyle stripe = ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.67f)))),
            Lengths = [(StyleLength.Stroke, new Metric.Points(1f))],
        };
        Seq<View> caption = bound.Refused.Map(static error => Seq<View>(new View.Text(error.Message) {
            Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
        })).IfNone(label);
        return new Bar<T>(bound) {
            Key = bound.Key,
            Spoken = Accessible.Derived with { LabelledBy = bound.Key.Caption() },
            Neutral = neutral,
            Band = band,
            Thumb = new BoxSizing(DarkroomInterface.Fixed(2f), DarkroomInterface.Fixed(kind.Thumb)),
            Behind = [new View.Mark(new Figure.Region { Second = band }) { Style = new(s_bed) }],
            Presentation = Some<Func<(View Track, View Entry), View>>(parts => new View.Flex(kind.Axis,
                kind.Axis == PhysicalAxis.Horizontal
                    ? [parts.Track with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(TrackHeight)) }, parts.Entry]
                    : [
                        new View.Flex(PhysicalAxis.Horizontal, [
                            new View.Flex(PhysicalAxis.Horizontal, caption) { Key = bound.Key.Caption(), Align = UnitPoint.Leading, Gap = Gap.Inner },
                            new View.Layers().Stretched(PhysicalAxis.Horizontal), .. actions, parts.Entry]) {
                            Align = UnitPoint.Leading, Gap = Gap.Inner,
                        }.Stretched(PhysicalAxis.Horizontal),
                        parts.Track with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(TrackHeight)) },
                    ]) {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Gap = kind.Axis == PhysicalAxis.Horizontal ? Gap.Group : Gap.Row,
                Align = UnitPoint.Center,
                Style = new(None) {
                    Opacity = Fraction.Create(on ? 1f : 0.6f),
                    Rules = new([
                        (s_bed, ViewStyle.Unpainted with { Fills = Seq(bed) }),
                        (StyleRole.Grid, stripe with { Strokes = Seq(new Stroke(new ColorValue.Ground())) }),
                        (StyleRole.Needle, stripe),
                        (StyleRole.Handle, stripe with {
                            Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.MaxValue))),
                            Strokes = Seq(new Stroke(new ColorValue.Ground())),
                        }),
                        (StyleRole.Span, ViewStyle.Unpainted with {
                            Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(on ? kind.Span : Fraction.MinValue))),
                        }),
                    ]),
                },
            }),
        };
    }

    private const float TrackHeight = 20f;

    // --- [RENDER]

    internal static Group<DarkroomState> Render { get; } = new() {
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.ToSeq().Bind(room => Rendering(room, snapshot.Format.Culture)),
    };

    private static Seq<Row<DarkroomState>> Rendering(DarkroomState room, CultureInfo culture)
        => room.Picture.Active.Filter(_ => room.RenderingPreview).Match(
            Some: active => DarkroomPanes.ActiveRender(room, culture) + Some(room.Picture)
                .Filter(picture => picture.SourceId == active.Id && picture.Frame.IsSome)
                .Map<Row<DarkroomState>>(_ => RenderSource(culture, DarkroomWords.FormatSpan(active.State.Elapsed, culture))).ToSeq(),
            None: () => room.Picture.Frame.ToSeq().Bind(frame => Rendered(room, culture, frame)));

    internal static Key RenderSourceKey { get; } = new Key.Named(nameof(RenderSource));

    private static Items<DarkroomState, GradedFrame> RenderSource(CultureInfo culture, string note) {
        string render = DarkroomWords.Write(culture, "Files.Layer.Render");
        return new(new(new Key.Named(nameof(PictureReading.Frame)), render, static state => Some(state.Picture.Frame.ToSeq()))) {
            Ordered = false, Removable = false,
            Identity = Some<Func<GradedFrame, Key>>(static _ => RenderSourceKey),
            Face = (state, source) => new Item<GradedFrame>(render) {
                Pinned = true, Note = note,
                Picture = Some<ItemPicture>(new ItemPicture.Live((source, state.Picture.Revision), size =>
                    RenderPicture.Frame(PictureCache.Of(state.Document), state, EffectChain.Empty, None, size))),
            },
        };
    }

    internal static Operation<DarkroomState> RenderAction(DarkroomState room, CultureInfo culture)
        => Row.Run<DarkroomState>(DarkroomWords.Write(culture, room.Picture.Frame.IsSome ? "Picture.Again" : "Picture.RenderEmpty"),
            static state => QueueRun.Act(state.Document, new RunAct.Now(state.Now))) with {
            Shown = static state => state.CanRender,
        };

    private static Seq<Row<DarkroomState>> Rendered(DarkroomState room, CultureInfo culture, GradedFrame frame) {
        QueuedRender entry = room.Now;
        string span = room.Run.Time(entry).Map(time => DarkroomWords.FormatSpan(time, culture))
            .Map(text => entry.Clay.IsSome ? DarkroomWords.Write(culture, "Picture.ClaySpan", ("span", text)) : text)
            .IfNone(() => DarkroomWords.Write(culture, "Picture.SizeNoTime", ("w", frame.Extent.Width), ("h", frame.Extent.Height)));
        Option<string> clock = room.Run.TakeOf(entry.Id).Bind(static take => take.FinishedAt).Map(at => DarkroomWords.FormatClock(at, DarkroomPlugIn.Zone, culture));
        return [
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Picture.Return"), static state => ViewRows.Page(state, DarkroomInterface.Picture)),
            new Group<DarkroomState>(Samples(LightPoint.Light), Samples(LightPoint.Kelvin), Samples(s_contrast)) {
                Name = DarkroomWords.Write(culture, "Picture.Test"), Folded = true,
            },
            RenderSource(culture, clock.Map(at => DarkroomWords.Write(culture, "Picture.SpanClock", ("span", span), ("clock", at))).IfNone(span)),
            .. Some(room.Picture.Changes.Count).Filter(static count => count > 0).Map(count => (Row<DarkroomState>)Row.Change<DarkroomState>(
                DarkroomWords.Write(culture, "Picture.ChangesCount", ("count", count)),
                static state => state.Tooled(state.View.Held<PictureTool.Changes>().IsSome ? None : Some<PictureTool>(new PictureTool.Changes())))).ToSeq(),
            RenderAction(room, culture) with { Emphasis = Emphasis.Primary },
        ];
    }

    private static Field<DarkroomState, T> Samples<T>(Property<DarkroomState, T> property) where T : notnull
        => new(property) {
            Steps = Some<(int, Func<DarkroomState, Option<ItemPicture>>)>((9, static stepped => Patch(stepped, stepped.Stack, EffectScale.Broad, stepped.View.Spot))),
        };

    private static Option<ItemPicture> Patch(DarkroomState room, EffectChain stack, EffectScale scale, UnitPoint spot)
        => room.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live((frame, room.Picture.Revision, stack, scale, spot),
            size => RenderPicture.Patch(PictureCache.Of(room.Document), room, stack, scale, spot, size)));

    internal static UnitPoint Spot(DarkroomState room, Effect effect)
        => effect.Kind.Scale == EffectScale.Fine ? room.View.Spot : room.Picture.SpotFor(effect.Id, room.View.Spot).IfNone(room.View.Spot);

    private static Option<(int Count, Func<Effect, Option<ItemPicture>> Picture)> Samples(DarkroomState room, Effect effect, Key setting)
        => Some<(int, Func<Effect, Option<ItemPicture>>)>((9, stepped =>
            (PicturePart.Offers(effect, setting) ? PicturePart.Flattened(stepped, setting) : stepped)
                .Bind(flat => room.Stack.Applied(new EffectEdit.Replace(flat with { Where = Coverage.Whole, On = true })))
                .ToOption().Bind(stack => Patch(room, stack, effect.Kind.Scale, Spot(room, effect)))))
            .Filter(_ => effect.On && room.Picture.Frame.IsSome);

    // --- [FILMS]

    private static Seq<Effect> Visible(EffectChain stack) => stack.Effects.Filter(effect => !stack.IsBase(effect)).Rev();

    private static Key EffectNameKey(Effect effect) => new Key.Named(nameof(EffectKind.Name)).Under(DarkroomInterface.KeyOf(effect.Id));

    internal static Option<Effect> Pointed(DarkroomState room, Option<Key> hover)
        => hover.Bind(key => room.Stack.Effects.Find(effect => key == EffectNameKey(effect)));

    internal static Fin<EffectChain> Without(EffectChain stack, Effect effect)
        => stack.Applied(new EffectEdit.Replace(effect with { On = false }));

    private static Fin<DarkroomState> Written(DarkroomState room, Seq<Effect> films) {
        HashMap<Guid, Effect> next = toHashMap(films.Map(static effect => (effect.Id, effect)));
        Seq<Effect> visible = Visible(room.Stack);
        Seq<EffectEdit> edits = visible.Bind(effect => next.Find(effect.Id).Match<Seq<EffectEdit>>(
            Some: changed => effect == changed ? [] : [new EffectEdit.Replace(changed)],
            None: () => [new EffectEdit.Remove(effect.Id)]));
        return room.Stack.Applied(edits).Bind(stack => {
            Seq<Guid> order = films.Rev().Map(static film => film.Id);
            Seq<Guid> slots = stack.Effects.Filter(effect => next.ContainsKey(effect.Id)).Map(static effect => effect.Id);
            HashMap<Guid, Guid> positions = toHashMap(slots.Zip(order));
            return stack.Effects.Map((effect, index) => (Id: positions.Find(effect.Id).IfNone(effect.Id), Index: index))
                .FoldM(stack, static (current, slot) => current.Effects[slot.Index].Id == slot.Id
                    ? current
                    : current.Applied(new EffectEdit.Move(slot.Id, slot.Index))).As();
        }).Map(stack => room with { Stack = stack, View = room.View with { Open = room.View.Open.Filter(id => stack.Find(id).IsSome) } });
    }

    private static readonly Property<Effect, float> s_mix = Property.Of(static (Effect held) => held.Mix);

    extension(EffectKind kind) {
        internal Option<Property<Effect>> Strength => kind.Main || Some<Property<Effect>>(s_mix).Filter(_ => kind.Mixes);
    }

    private static Operation<Effect> Variation(DarkroomState room, Guid id, Key setting)
        => Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Two"), _ =>
            DarkroomState.Write(room.Document, view => view with { Tool = Some<PictureTool>(new PictureTool.Vary(id, setting)), Preview = None })) with {
            Icon = DarkroomPanes.IconFor("Two"),
        };

    public static Items<DarkroomState, Effect> Films(Snapshot<DarkroomState> snapshot, Arrangement.List rows, Option<Func<Effect, View>> detail = default) {
        Seq<Effect> listed = snapshot.Targets.Head.ToSeq().Bind(static room => Visible(room.Stack)).Strict();
        bool divided = listed.Exists(static effect => effect.Kind.Stage == EffectStage.Display)
            && listed.Exists(static effect => effect.Kind.Stage == EffectStage.SceneLight);
        HashMap<Key, Guid> ids = toHashMap(listed.Map(static effect => (DarkroomInterface.KeyOf(effect.Id), effect.Id)));
        Property<DarkroomState, Seq<Key>> opened = Property.Of(static (DarkroomState room) => room.View.Open)
            .Mapped(open => open.Map(DarkroomInterface.KeyOf).Filter(ids.ContainsKey),
                keys => keys.Traverse(key => ids.Find(key).ToFin(Fault.Of(DarkroomReason.Missing, key))).As());
        CultureInfo culture = snapshot.Format.Culture;
        return new(new Property<DarkroomState, Seq<Effect>>(new Key.Named(nameof(EffectChain.Effects)), DarkroomWords.Write(LocalText.Culture, "Picture.Effects"),
            static room => Some(Visible(room.Stack))) {
            Write = Some(Written),
        }) {
            Arrangement = rows,
            Viewed = Some<Func<DarkroomState, HashSet<Key>, IO<Unit>>>(static (state, visible) =>
                DarkroomState.Write(state.Document, view => view with { Visible = visible })),
            Removable = false,
            Identity = Some<Func<Effect, Key>>(static effect => DarkroomInterface.KeyOf(effect.Id)),
            Selected = Some<Field<DarkroomState>>(new Field<DarkroomState, Seq<Key>>(opened)),
            Face = (room, effect) => {
                bool open = room.View.Open.Exists(id => id == effect.Id);
                Option<string> range = effect.Kind.Main.Bind(main => PicturePart.Range(effect, main.Key, snapshot.Format));
                string power = DarkroomWords.Write(culture, effect.On ? "Picture.ToggleOff" : "Picture.ToggleOn", ("effect", effect.Kind.Name));
                string disclosure = DarkroomWords.Write(culture, open ? "Picture.Shut" : "Picture.Open");
                IO<Unit> ToggleSettings(Effect held)
                    => DarkroomState.Write(room.Document, view => view with {
                        Open = view.Open.Exists(id => id == held.Id) ? view.Open.Filter(id => id != held.Id) : view.Open.Add(held.Id),
                    });
                Option<Property<Effect>> strength = effect.Kind.Strength;
                Option<Operation<Effect>> test = strength.Map(main => Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Test"),
                    held => Test(room, held, main.Key)) with { Icon = DarkroomPanes.IconFor("Steps") });
                Option<Operation<Effect>> vary = effect.Kind.Main.Filter(main => PicturePart.Offers(effect, main.Key)).Map(main => Variation(room, effect.Id, main.Key));
                Seq<View> actions = (test.ToSeq() + vary.ToSeq()).Map<View>(command => new View.Layers(Form.Button(
                    new Operation<DarkroomState>(_ => command.Effect(effect)) { Icon = command.Icon, Help = command.Name }, snapshot)) {
                    Style = new(open || range.IsSome ? None : Some(StyleRole.Actions)),
                });
                Key title = EffectNameKey(effect);
                Fraction ink = effect.On ? Fraction.MaxValue : Fraction.Create(0.55f);
                Seq<View> label = [
                    new View.Layers(new View.Text(effect.Kind.Name) {
                        Key = title, Role = TypeRole.Label, MaxLines = 1,
                        Style = new(None) { Opacity = ink },
                    }) {
                        Behavior = Behavior.None with {
                            Part = new Part.Choose([title]) {
                                Activated = Some<Func<Key, IO<Unit>>>(_ => ToggleSettings(effect)),
                                Ordered = false,
                            },
                        },
                    },
                    .. effect.On ? [] : Seq<View>(new View.Text(DarkroomWords.Write(culture, "Picture.Inactive")) { Role = TypeRole.Note, MaxLines = 1 }),
                    .. Some(effect.Where).Filter(where => effect.On && where != Coverage.Whole).Map<View>(where =>
                        new View.Text(PicturePart.Title(room, where, brief: true)) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq(),
                ];
                return new Item<Effect>(effect.Kind.Name) {
                    Section = divided ? Some(DarkroomWords.Stage(effect.Kind.Stage, culture)) : None,
                    On = Some(Row.Of(static (Effect held) => held.On) with {
                        Control = new FieldForm<bool>.Drawn(bound => new Toggle(bound with { Name = power }) {
                            Form = ControlForm.Button, Icon = DarkroomPanes.IconFor("Power"),
                            Behavior = Behavior.None with { Help = new View.Text(power) },
                            Style = new(None) { Opacity = ink },
                        }),
                    }),
                    Value = strength.Filter(_ => range.IsNone).Map(main => main.Open(new Parameter(main, effect, label, actions)) with {
                        Steps = Samples(room, effect, main.Key),
                    }),
                    Presentation = Some<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>>(parts => {
                        View bar = parts.Value.IfNone(() => new View.Flex(PhysicalAxis.Horizontal, [
                            .. label, new View.Layers().Stretched(PhysicalAxis.Horizontal), .. actions,
                            .. range.Map<View>(static text => new View.Text(text) { Role = TypeRole.Value }).ToSeq(),
                        ]) { Align = UnitPoint.Leading, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } });
                        View chevron = new View.Layers {
                            Style = new(StyleRole.Chevron) { States = open ? [StyleState.Chosen] : [] },
                            Behavior = Behavior.None with { Part = new Part.Press(_ => ToggleSettings(effect)), Help = new View.Text(disclosure) },
                            Spoken = Accessible.Derived with {
                                Label = disclosure,
                                Role = AccessRole.Disclosure,
                                Expanded = open,
                            },
                        };
                        return new View.Flex(PhysicalAxis.Vertical, [
                            new View.Flex(PhysicalAxis.Horizontal, [
                                .. parts.Toggle.ToSeq(), chevron, bar.Stretched(PhysicalAxis.Horizontal),
                            ]) { Gap = Gap.Inner, Align = UnitPoint.Leading }.Stretched(PhysicalAxis.Horizontal),
                            .. detail.Filter(_ => open).Map(draw => (View)new View.Flex(PhysicalAxis.Horizontal,
                                new View.Layers { BoxSizing = new BoxSizing(DarkroomInterface.Fixed(19f), Sizing.Content) },
                                DarkroomInterface.Rule(PhysicalAxis.Vertical),
                                draw(effect).Stretched(PhysicalAxis.Horizontal)) { Gap = Gap.Float }).ToSeq(),
                        ]) { Gap = Gap.Row }.Stretched(PhysicalAxis.Horizontal);
                    }),
                    Actions = [
                        .. test.ToSeq(), .. vary.ToSeq(),
                        Row.Change<Effect>(power, static held => held with { On = !held.On }),
                        Row.Run<Effect>(disclosure, held => ToggleSettings(held)),
                        Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Views.Duplicate"), held
                            => room.Apply(new EffectEdit.Insert(held with { Id = Guid.CreateVersion7() },
                            Some(room.Stack.Effects.TakeWhile(film => film.Id != held.Id).Count + 1)))),
                        Row.Change<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Reset"), static held => held.Kind.First with { Id = held.Id }),
                        Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.SaveEffect"), held => {
                            string title = DarkroomWords.Write(LocalText.Culture, "Picture.SaveEffect");
                            return DarkroomPanel.Asked(room.Document, new Question<LookDraft>(title, new LookDraft(held.Kind.Name, LookPlace.Document),
                                new Group<LookDraft>(Row.Of(static (LookDraft draft) => draft.Name),
                                    Row.Choose<LookDraft, LookPlace>(DarkroomWords.Write(LocalText.Culture, "Command.Place"), _ => room.Looks.SavePlaces,
                                        static (draft, place) => draft with { Place = place }) with {
                                        Face = (_, place) => new Item<LookPlace>(DarkroomWords.Place(place, culture)),
                                    })), draft => {
                                        LookEdit.Saved save = new(new Looks.Look.Single(Guid.CreateVersion7(), draft.Name, draft.Place, held));
                                        return LookLibrary.Edit(room.Document, save, DarkroomWords.Undo(save, room.Looks, culture));
                                    });
                        }),
                        Remove(room),
                    ],
                };
            },
        };
    }

    internal static Group<DarkroomState> Exploded(Snapshot<DarkroomState> snapshot, SolvedTheme theme, SKSize viewport) {
        CultureInfo culture = snapshot.Format.Culture;
        string name = snapshot.Targets.Head.Bind(static room => room.BaseLook).Map(static look => look.Name)
            .IfNone(() => DarkroomWords.Write(culture, "Light.AsRendered"));
        int count = snapshot.Targets.Head.Map(static room => Visible(room.EffectiveStack).Count).IfNone(0);
        Arrangement.Sheets sheets = DarkroomInterface.Sheets;
        float maximum = (viewport.Height - 260f) / int.Max(1, count);
        static Key Identity(Option<Effect> layer) => layer.Map(static effect => DarkroomInterface.KeyOf(effect.Id)).IfNone(DarkroomInterface.Picture);
        Property<DarkroomState, Option<Key>> visibility = new(new Key.Named(nameof(PictureTool.Layers.Hidden)), name, static _ => Some(Option<Key>.None)) {
            Write = Some<Func<DarkroomState, Option<Key>, Fin<DarkroomState>>>(static (room, key) =>
                (from tool in room.View.Held<PictureTool.Layers>()
                 from layer in key
                 let hidden = tool.Hidden.Contains(layer) ? tool.Hidden.Remove(layer) : tool.Hidden.Add(layer)
                 select room.Tooled(Some<PictureTool>(tool with { Hidden = hidden }))).IfNone(room)),
        };
        return new Group<DarkroomState>(Row.Show<DarkroomState>(name, _ =>
            new View.Flex(PhysicalAxis.Vertical, new View.Text(name) { Role = TypeRole.Title },
                new View.Text(DarkroomWords.Write(culture, "Layers.Order", ("count", count))) { Role = TypeRole.Note }) { Gap = Gap.Inner }),
            new Items<DarkroomState, Option<Effect>>(new Property<DarkroomState, Seq<Option<Effect>>>(
            new Key.Named(nameof(Exploded)), name, static room => Some(Visible(room.EffectiveStack).Map(static effect => Some(effect)).Add(None)))) {
                Arrangement = Some<Arrangement>(sheets with {
                    Width = new Metric.Points(float.Min(theme.Points(sheets.Width), viewport.Width / 2f)),
                    Pitch = sheets.Pitch with { Max = new Metric.Points(float.Max(0f, float.Min(maximum, sheets.Pitch.Max.Map(theme.Points).IfNone(maximum)))) },
                }),
                Ordered = false,
                Removable = false,
                Identity = Some(Identity),
                Selected = Some<Field<DarkroomState>>(new Field<DarkroomState, Option<Key>>(visibility)),
                Activated = Some<Func<DarkroomState, Option<Effect>, IO<Unit>>>(static (room, layer) => DarkroomState.Write(room.Document, view => view with {
                    Open = layer.Map(effect => view.Open.Filter(id => id != effect.Id).Add(effect.Id)).IfNone([]),
                    Tool = None,
                    Preview = None,
                })),
                Face = (room, layer) => {
                    EffectChain stack = room.EffectiveStack;
                    PictureCache cache = PictureCache.Of(room.Document);
                    bool light = !theme.Dark;
                    bool hidden = room.View.Held<PictureTool.Layers>().Exists(tool => tool.Hidden.Contains(Identity(layer)));
                    return layer.Match(
                        Some: effect => {
                            bool hover = snapshot.Hovered == Some(DarkroomInterface.KeyOf(effect.Id));
                            return new Item<Option<Effect>>(effect.Kind.Name) {
                                Omitted = hidden || !effect.On,
                                Note = DarkroomWords.FilmCaption(effect, room.Picture.Reaches.Find(effect.Id), hover, culture),
                                Picture = Some<ItemPicture>(new ItemPicture.Live((room.Picture.SourceId, room.Picture.Revision, stack, effect.Id, hover, light),
                                    size => RenderPicture.Film(cache, room with { Stack = stack }, effect, DarkroomWords.FilmGain(hover), light, size)
                                        .Map(static film => film.Image))),
                            };
                        },
                        None: () => new Item<Option<Effect>>(DarkroomWords.Write(culture, "Files.Layer.Render")) {
                            Omitted = hidden,
                            Note = DarkroomWords.Write(culture, "Layers.Base"),
                            Picture = Some<ItemPicture>(new ItemPicture.Live((room.Picture.SourceId, room.Picture.Revision, stack),
                                size => RenderPicture.Frame(cache, room, EffectChain.Validated(stack.Effects.Filter(stack.IsBase)), None, size))),
                        });
                },
            }) {
            Actions = [Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Pill.Done"), static room => room.Tooled(None))],
        };
    }

    private static View.Flex Comparison(DarkroomState room, Effect effect) {
        View Hold(string caption, Fin<EffectChain> stack, Option<Guid> difference = default) {
            Option<PicturePreview> preview = stack.ToOption().Map<PicturePreview>(chain => new PicturePreview.Chain(chain, difference));
            return new View.Layers(new View.Text(caption)) {
                Style = new(StyleRole.Button),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = caption },
                Behavior = Behavior.None with {
                    Part = new Part.Press(static _ => unitIO) {
                        Held = Some<Func<bool, IO<Unit>>>(down => DarkroomState.Write(room.Document, view =>
                            down ? view with { Preview = preview } : view.Preview == preview ? view with { Preview = None } : view)),
                    },
                },
            };
        }

        Fin<EffectChain> enabled = room.Stack.Applied(new EffectEdit.Replace(effect with { On = true }));
        return new View.Flex(PhysicalAxis.Horizontal, Hold(DarkroomWords.Write(LocalText.Culture, "Picture.With"), enabled),
            Hold(DarkroomWords.Write(LocalText.Culture, "Picture.Without"), Without(room.Stack, effect)),
            Hold(DarkroomWords.Write(LocalText.Culture, "Picture.Where"), enabled, Some(effect.Id)));
    }

    private static IO<Unit> Test(DarkroomState room, Effect effect, Key setting)
        => DarkroomState.Write(room.Document, view => view with {
            Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Strengths(effect.Id, setting)))),
            Preview = None,
        });

    private static Operation<Effect> Remove(DarkroomState room)
        => Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Remove"), held => room.Apply(new EffectEdit.Remove(held.Id))
            >> DarkroomState.Write(room.Document, view => view with { Open = view.Open.Filter(id => id != held.Id) })) with {
            Icon = DarkroomPanes.IconFor("Remove"),
            Emphasis = Emphasis.Destructive,
        };

    private sealed record Parameter(Property<Effect> Property, Effect Effect, Seq<View> Label = default,
        Seq<View> Actions = default, Option<Field<Effect>> Field = default) : IShapeReader<Field<Effect>> {
        public Field<Effect> Read<T>() where T : notnull
            => Property switch {
                Property<Effect, T> member => Field.Match(
                    Some: held => held is Field<Effect, T> row && member.Domain(Effect) is Domain<T>.Measured
                        ? row with { Control = new FieldForm<T>.Drawn(static bound => Track(bound, Slider.Setting)) } : held,
                    None: () => new Field<Effect, T>(member) {
                        Control = new FieldForm<T>.Drawn(bound => Track(bound, Slider.Strength, Label, effect: Effect, actions: Actions)),
                    }),
                _ => Fault.Of(UIReason.Derived, Property.Key).Throw<Field<Effect>>(),
            };
    }

    // --- [SETTINGS]

    private sealed record Settings(Option<DarkroomState> Room) : EffectReader<Seq<Group<Effect>>> {
        private static readonly Property<Effect, Option<float>> s_threshold = Effect.Setting(static (Bloom state) => state.Threshold);
        private static readonly Property<Effect, ShortSideLength> s_spread = Effect.Setting(static (Bloom state) => state.Size);

        private static readonly Seq<Group<Motion>> s_motion =
            Group.Derived<MotionCurve>().Map(static group => group.Under<Motion>(static held => Some(held.Curve), static (held, curve) => held with { Curve = curve }))
            + Group.Derived<EffectClock>().Map(static group => group.Under<Motion>(static held => Some(held.Clock), static (held, clock) => held with { Clock = clock }));

        public override Seq<Group<Effect>> Read<T>(Effect<T> effect) {
            Seq<(Key Setting, string Name)> settings = effect.Kind.Mixes ? Motion.Settings(effect.State) : [];
            Seq<Group<Effect>> comparisons = Room.ToSeq().Map(room => new Group<Effect>(
                    Row.Show<Effect>(nameof(Comparison), current => Comparison(room, current)) with { Shown = _ => room.Picture.Frame.IsSome },
                    Row.Choose<Effect, Looks.Look.Single>(DarkroomWords.Write(LocalText.Culture, "Views.Apply"), held => room.Looks.Fitting(held.Kind),
                        static (held, look) => look.Effect.Replacing(held)) with {
                        Face = static (_, look) => new Item<Looks.Look.Single>(look.Name),
                        Shown = held => !room.Looks.Fitting(held.Kind).IsEmpty,
                    }) with { Name = DarkroomWords.Write(LocalText.Culture, "Picture.With"), Folded = true });
            Seq<Group<Effect>> derived = Group.Derived<T>().Map(group => Fields(group.Under<Effect>(
                    static held => held is Effect<T> own ? Some(own.State) : None,
                    static (held, state) => held is Effect<T> own ? own with { State = state } : Fault.Of(DarkroomReason.Missing, held.Id)))).Strict();
            Option<Key> primary = Room.Bind(room => effect.Kind.Main.Filter(member =>
                PicturePart.Range(effect, member.Key, RhinoQuantities.Of(room.Document)).IsNone).Map(static member => member.Key));
            bool Main(Row<Effect> row) => primary.IsSome && row.Key == primary;
            bool bloom = Room.IsSome && effect is Effect<Bloom>;
            Seq<Group<Effect>> other = derived.Map(group => group with { Rows = group.Rows.Filter(row => !Main(row)).Strict() })
                .Filter(static group => !group.Rows.IsEmpty).Strict();
            Seq<Key> shown = [s_threshold.Key, s_spread.Key];
            Seq<Row<Effect>> rows = derived.Bind(static group => group.Rows).Strict();
            Seq<Group<Effect>> groups = bloom ? [new Group<Effect>(shown.Choose(key => rows.Find(row => row.Key == Some(key))))] : other;
            Seq<Row<Effect>> actions = rows.Filter(Main).Bind<Row<Effect>>(static row => row is Field<Effect> field
                ? [.. field.Actions, .. field.Folded.ToSeq()] : []);
            Seq<Row<Effect>> rest = bloom ? actions + other.Bind(static group => group.Rows).Filter(row => !row.Key.Exists(key => shown.Exists(held => held == key))) : actions;
            Seq<Group<Effect>> advanced = rest.IsEmpty ? [] : [new Group<Effect>(rest) { Name = DarkroomWords.Write(LocalText.Culture, "Picture.Advanced"), Folded = true }];
            return effect.Kind.Mixes ? [
                .. groups,
                new([
                    .. Some(s_mix).Filter(_ => Room.IsNone || effect.Kind.Main.IsSome).Map(member => Room.IsSome
                        ? member.Open(new Parameter(member, effect, Field: new Field<Effect, float>(member)))
                        : new Field<Effect, float>(member)).ToSeq(),
                    .. Room.ToSeq().Map(room => (Row<Effect>)Tool(room, DarkroomWords.Write(LocalText.Culture,
                        "Picture.Placement", ("place", PicturePart.Title(room, effect.Where))),
                        new PictureTool.Part(effect.Id, PartBy.Material))),
                    new Group<Effect>([
                        Row.Show<Effect>(nameof(Effect.Blend), static _ => new View.Text(DarkroomWords.Write(LocalText.Culture, "Picture.Blend")) { Role = TypeRole.Label }),
                        Row.Of(static (Effect held) => held.Blend), .. Room.Map(Remove).ToSeq(),
                    ]) { Arrangement = new Arrangement.Sentence() },
                    Row.Of(static (Effect held) => held.Exposure) with { Shown = static held => held.Kind.Exposure.IsSome },
                ]),
                .. advanced,
                new([
                    Row.Choose<Effect, (string Name, Coverage Place)>(DarkroomWords.Write(LocalText.Culture, "Command.Where"),
                        static _ => Coverage.Named, static (held, named) => held with { Where = named.Place }) with {
                        Face = static (_, named) => new Item<(string Name, Coverage Place)>(StateShape.Worded(named.Name)),
                    },
                    new Items<Effect, CoverageLayer>(Property.Of(static (Effect held) => held.Where.Layers,
                        static (held, layers) => held with { Where = new Coverage(layers) })) {
                        Added = Some<Command<Effect>>(Row.Change<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.AddLayer"), static held =>
                            held with { Where = new Coverage(held.Where.Layers.Add(CoverageSource.Ramp.Default)) })),
                        Face = (_, layer) => new Item<CoverageLayer>(StateShape.Worded(layer.Source.GetType().Name)) {
                            Body = Group.Derived<CoverageLayer>().Map(Owners),
                        },
                    },
                ]) { Name = DarkroomWords.Write(LocalText.Culture, "Picture.Where"), Folded = true },
                new(Row.Each(static (Effect held) => held.Motions) with {
                    Ordered = false,
                    Identity = Some<Func<Motion, Key>>(static motion => motion.Setting),
                    Face = (_, motion) => new Item<Motion>(settings.Find(setting => setting.Setting == motion.Setting)
                        .Map(static setting => setting.Name).IfNone(motion.Setting.Identifier)) { Body = s_motion },
                }) { Name = DarkroomWords.Write(LocalText.Culture, "Picture.Motions"), Folded = true, Shown = static held => !held.Motions.IsEmpty },
                .. comparisons,
            ] : [.. groups, .. Room.Map(room => new Group<Effect>(Remove(room))).ToSeq(), .. advanced, .. comparisons];

            Group<Effect> Fields(Group<Effect> group)
                => group with {
                    Rows = group.Rows.Choose(Option<Row<Effect>> (row) => row switch {
                        Group<Effect> inner => Some<Row<Effect>>(Fields(inner)),
                        Field<Effect, float> { Member.Key: Key.Path { Segments.IsEmpty: true } } when Room.IsSome && effect is Effect<Bloom> => None,
                        Field<Effect, Option<string>> font when effect is Effect<GlyphCells> && font.Member.Key == new Key.Named(nameof(GlyphCells.Font))
                            => Some<Row<Effect>>(font with {
                                Member = font.Member with { Domain = static _ => new Domain<Option<string>>.Offered([None, .. GlyphFonts.Installed.Map(Some)]) },
                                Face = static (_, face) => new Item<Option<string>>(face.IfNone(() => DarkroomWords.Write(LocalText.Culture, "Picture.Font.System"))),
                            }),
                        Field<Effect, string> { Member.Key: Key.Path { Segments.IsEmpty: true } } when effect is Effect<GlyphCells> => None,
                        Field<Effect> field => Decorated(field with {
                            Folded = field.Folded.Map(Fields),
                            Actions = settings.Filter(setting => setting.Setting == field.Property.Key && !effect.Motions.Exists(motion => motion.Setting == setting.Setting))
                                .Map(static setting => (Command<Effect>)Row.Change<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Animate"), held =>
                                    held with { Motions = held.Motions.Add(new Motion(setting.Setting, MotionCurve.Wander.Default)) })),
                        }),
                        Command<Effect> or Display<Effect> => row,
                    }),
                };

            Field<Effect> Decorated(Field<Effect> field)
                => Room.Map(room => {
                    Key setting = field.Property.Key;
                    bool hue = (effect is Effect<SelectiveColor> or Effect<HueIsolation> && setting == s_range) || (effect is Effect<HueCurveGrade> && setting == s_curves);
                    bool vary = PicturePart.Offers(effect, setting);
                    bool Active(Effect held) => PicturePart.Range(held, setting, RhinoQuantities.Of(room.Document)).IsSome;
                    Field<Effect> control = field switch {
                        Field<Effect, Option<float>> threshold when effect is Effect<Bloom> && setting == s_threshold.Key => threshold with {
                            Control = new FieldForm<Option<float>>.Drawn(bound => new View.Flex(PhysicalAxis.Horizontal, [
                                new Toggle(bound.Focused(static stops => Some(stops.IsSome), static (_, on) => Some(0f).Filter(_ => on))) {
                                    Form = ControlForm.Check,
                                    Content = bound.Value.Filter(static stops => stops.IsNone)
                                        .Map<View>(_ => new View.Text(DarkroomWords.Write(bound.Format.Culture, "Picture.AllLight"))).ToSeq(),
                                },
                                .. bound.Value.Bind(identity).Map<View>(_ => Track(bound.Focused(static stops => stops, static (_, stops) => Some(stops)) with {
                                    Domain = new Domain<float>.Measured(new Scale(s_stops) { Step = 0.01d, Usual = (-4d, 4d) }),
                                }, Slider.Setting)).ToSeq(),
                            ]) { Align = UnitPoint.Leading }),
                        },
                        Field<Effect, ShortSideLength> spread when effect is Effect<Bloom> && setting == s_spread.Key => spread with {
                            Name = DarkroomWords.Write(LocalText.Culture, "Picture.Spread"),
                            Control = new FieldForm<ShortSideLength>.Drawn(Spread),
                        },
                        _ when vary && Active(effect) && setting is Key.Path { Segments: var path } && path.Last == Some(s_value)
                            => field.Property.Open(new Paired<T>(field, path.Take(path.Count - 1))),
                        _ => field.Property.Open(new Parameter(field.Property, effect, Field: field)),
                    };
                    return control with {
                        Steps = Samples(room, effect, setting),
                        Action = hue
                            ? Some<(Command<Effect>, Func<Effect, bool>)>((Tool(room, DarkroomWords.Write(LocalText.Culture,
                                "Picture.PickHue"), new PictureTool.HuePick(effect.Id, setting)),
                                _ => room.View.Held<PictureTool.HuePick>().Exists(pick => pick.Effect == effect.Id)))
                            : vary ? Some<(Command<Effect>, Func<Effect, bool>)>((Variation(room, effect.Id, setting), Active)) : None,
                    };
                }).IfNone(field);
        }

        private static readonly Key s_range = Property.Of(static (SelectiveColor state) => state.Range).Key;
        private static readonly Key s_curves = Property.Of(static (HueCurveGrade state) => state.Curves).Key;
        private static readonly Key s_value = Property.Of(static (Varying<float> state) => state.Value).Key;

        private static Bar<float> Spread(Bound<ShortSideLength> bound)
            => Track(bound.Focused(static size => Some<float>(size),
                static (_, share) => ShortSideLength.TryCreate(share, out ShortSideLength? size, out Fault<ImagingReason>? fault) ? size : fault) with {
                Domain = new Domain<float>.Measured(Scale.Percent with { High = double.PositiveInfinity, Usual = (0d, 1d) }),
            }, Slider.Setting);

        private static Operation<Effect> Tool(DarkroomState room, string name, PictureTool tool)
            => Row.Run<Effect>(name, _ => DarkroomState.Write(room.Document, view => view with { Tool = Some(tool), Preview = None }));

        private Group<CoverageLayer> Owners(Group<CoverageLayer> group)
            => group with {
                Rows = group.Rows.Map(Row<CoverageLayer> (row) => row switch {
                    Items<CoverageLayer, Guid> owners => owners with {
                        Ordered = false,
                        Face = (_, id) => new Item<Guid>(Room.Map(room => room.OwnerName(id)).IfNone(id.ToString("D"))),
                    },
                    Group<CoverageLayer> nested => Owners(nested),
                    Field<CoverageLayer> or Display<CoverageLayer> or Command<CoverageLayer> => row,
                }),
            };
    }

    private sealed record Paired<T>(Field<Effect> Field, Seq<Key> Parent) : IShapeReader<Field<Effect>> where T : class, IEffect<T> {
        public Field<Effect> Read<TValue>() where TValue : notnull {
            Property<T, Varying<TValue>> owner = Property.Of<T, Varying<TValue>>(Parent);
            return new Field<Effect, Varying<TValue>>(owner.Under<Effect>(
                static held => held is Effect<T> own ? Some(own.State) : None,
                static (held, state) => held is Effect<T> own ? own with { State = state } : Fault.Of(DarkroomReason.Missing, held.Id))) {
                Name = Field.Name, Folded = Field.Folded, Actions = Field.Actions,
            };
        }
    }

    public static Fin<Effect> AppliedHue(Effect effect, Vector3 linearLight)
        => effect switch {
            Effect<SelectiveColor> held => held.State.Range.Around(linearLight).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueIsolation> held => held.State.Range.Around(linearLight).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueCurveGrade> held => HueRange.Create(Vector3.Zero, new Vector3(1f / 6f), Vector3.Zero).Around(linearLight)
                .Bind(around => toSeq(HueCurveKind.Items).Filter(static kind => kind.Periodic).FoldM(held.State, (state, curve) => state.Pinned(curve, around)).As())
                .Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        };

    // --- [GALLERY]

    public static Fin<EffectChain> Tried(EffectChain stack, EffectKind kind)
        => stack.Effects.Exists(effect => effect.Kind == kind) ? stack : stack.Applied(new EffectEdit.Insert(kind.First switch {
            Effect<SceneExposure> exposure => exposure with { State = new SceneExposure(1f) },
            Effect<Defocus> blur => blur with { State = blur.State with { Radius = ShortSideLength.Create(0.5f) } },
            var effect => effect,
        }));

    internal static Seq<EffectKind> Available(EffectChain stack)
        => stack.Effects.Exists(static effect => effect is Effect<ImageFormation>)
            ? EffectCatalog.Standard.Kinds.Filter(static kind => kind is not EffectKind<ImageFormation>)
            : EffectCatalog.Standard.Kinds;

    internal static EffectEdit.Insert Insertion(EffectKind kind) => new(kind.First with { Id = Guid.CreateVersion7() });

    public static Fin<EffectChain> Inserted(EffectChain stack, EffectKind kind) => stack.Applied(Insertion(kind));

    private static Seq<Row<DarkroomState>> Gallery(DarkroomState room, Bound<string> query, string text) {
        Search search = Search.Of(text);
        CultureInfo culture = LocalText.Culture;
        bool Matches(string term) => search.Terms.IsEmpty || search.Matches(term, culture);
        Seq<EffectKind> kinds = Available(room.Stack).Filter(kind => Matches(kind.Name) || Matches(kind.Family.Caption) || kind.Synonyms.Exists(Matches)).Strict();
        Seq<Looks.Look.Stack> looks = room.Looks.Stacks.Filter(look => !search.Terms.IsEmpty && Matches(look.Name)).Strict();
        IO<Unit> Close() => query.Write(EditPhase.Cancel, "") >> DarkroomState.Write(room.Document, static view => view with { Preview = None });
        return kinds.IsEmpty && looks.IsEmpty
            ? [Row.Show<DarkroomState>(nameof(Search), _ => new View.Text(DarkroomWords.Write(culture, "Refusal.Search.Empty", ("query", text)))) with {
                Terms = [text],
            }]
            : [
                .. toSeq(EffectFamily.Items).Choose(family => {
                    Seq<EffectKind> members = kinds.Filter(kind => kind.Family == family).Strict();
                    string label = DarkroomWords.Write(culture, "Picture.FamilyLay", ("family", family.Caption));
                    return Some<Row<DarkroomState>>(new Group<DarkroomState>(new Items<DarkroomState, EffectKind>(
                        new(new Key.Named(family.Caption), family.Caption, _ => Some(members))) {
                        Arrangement = DarkroomInterface.Gallery,
                        Ordered = false, Removable = false,
                        Identity = Some<Func<EffectKind, Key>>(static kind => DarkroomInterface.KeyOf(kind.Id)),
                        Hovered = Some<Func<DarkroomState, Option<EffectKind>, IO<Unit>>>(static (state, choice) => DarkroomState.Write(state.Document, view => view with {
                            Preview = choice.Bind(kind => Tried(state.Stack, kind).ToOption()).Map<PicturePreview>(static stack => new PicturePreview.Chain(stack)),
                        })),
                        Activated = Some<Func<DarkroomState, EffectKind, IO<Unit>>>((state, kind) => {
                            EffectEdit.Insert insert = Insertion(kind);
                            return state.Apply(insert) >> DarkroomState.Write(state.Document, view => view with { Open = view.Open.Add(insert.Effect.Id) }) >> Close();
                        }),
                        Face = static (state, kind) => new Item<EffectKind>(kind.Name) {
                            Terms = kind.Synonyms.Add(kind.Family.Caption),
                            Note = state.Stack.Effects.Exists(held => held.Kind == kind) ? Some("•") : None,
                            Picture = state.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live((frame, state.Picture.Revision, state.Stack, kind.Id), size =>
                                RenderPicture.GalleryTile(PictureCache.Of(state.Document), state, kind, size))),
                        },
                    }) {
                        Name = family.Caption, Arrangement = DarkroomInterface.Gallery,
                        Actions = [Row.Run<DarkroomState>(label, state => DarkroomState.Write(state.Document, view =>
                            view with { Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Family(family)))) }) >> Close()) with {
                            Icon = DarkroomPanes.IconFor("Strip"),
                        }],
                    }).Filter(_ => !members.IsEmpty);
                }),
                .. Some(looks).Filter(static held => !held.IsEmpty).Map(held => (Row<DarkroomState>)new Items<DarkroomState, Looks.Look.Stack>(
                    new(new Key.Named(nameof(DarkroomState.Looks)), nameof(DarkroomState.Looks), _ => Some(held))) {
                    Arrangement = DarkroomInterface.Gallery,
                    Ordered = false, Removable = false,
                    Hovered = Some<Func<DarkroomState, Option<Looks.Look.Stack>, IO<Unit>>>(static (state, choice) =>
                        DarkroomState.Write(state.Document, view => view with { Preview = choice.Map<PicturePreview>(static look => new PicturePreview.Look(look.Id)) })),
                    Activated = Some<Func<DarkroomState, Looks.Look.Stack, IO<Unit>>>((state, look) =>
                        LookLibrary.Apply(state.Document, look, DarkroomWords.AppliedLook(look.Name, culture)) >> Close()),
                    Face = static (state, look) => new Item<Looks.Look.Stack>(look.Name) {
                        Picture = state.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live((frame, state.Picture.Revision, look), size =>
                            RenderPicture.Frame(PictureCache.Of(state.Document), state, look.On(state.Stack), None, size))),
                    },
                }).ToSeq(),
            ];
    }

    // --- [RHINO]

    public static Func<RhinoDoc, StateSource<EffectChain>, HostView.Section> Section { get; } = static (_, source) => new HostView.Section {
        Identity = typeof(DarkroomEffect),
        Presentation = new Presentation(nameof(Darkroom)),
        Children = [Seq(new Group<EffectChain>(
            new Items<EffectChain, Effect>(Property.Of(static (EffectChain stack) => stack.Effects) with {
                Write = Some<Func<EffectChain, Seq<Effect>, Fin<EffectChain>>>(static (stack, effects) => EffectChain.Validated(effects, stack.Unread)),
            }) {
                Added = Some<Command<EffectChain>>(Row.Choose<EffectChain, EffectKind>(DarkroomWords.Write(LocalText.Culture, "Picture.AddEffect"), Available, Inserted) with {
                    Face = static (_, kind) => new Item<EffectKind>(kind.Name) { Section = Some(kind.Family.Caption) },
                }),
                Face = static (_, effect) => new Item<Effect>(effect.Kind.Name) {
                    Section = Some(DarkroomWords.Stage(effect.Kind.Stage, LocalText.Culture)),
                    On = Some(Row.Of(static (Effect held) => held.On)),
                    Body = effect.Read(new Settings(None)),
                },
            })).In(DarkroomPlugIn.Clock, _ => source)],
    };
}
