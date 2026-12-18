using System.Globalization;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rhino;
using Rhino.UI;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PicturePart {
    private static readonly Unicolour s_outline = new(ColourSpace.Rgb, 1d);
    private static readonly Unicolour s_shade = new(ColourSpace.Rgb, 0d);
    internal static Notation.Number Stops { get; } = new(1) { Signed = true, Suffix = DarkroomWords.Write(LocalText.Culture, "Light.Stops") };
    internal static Scale LightStops { get; } = new Scale(Stops).Within(-6d, 5d) with { Step = 0.1d };
    private static readonly Scale s_distance = Scale.Length.Above(1d);
    private static readonly UnitsNet.Length s_maskDistance = UnitsNet.Length.FromMeters(25d);
    private static readonly Key s_value = new Key.Named(nameof(Varying<>.Value));
    private static readonly Key s_least = new Key.Named(nameof(Varying<>.Least));
    private static readonly Key s_follows = new Key.Named(nameof(Varying<>.Follows));

    private static readonly Command<DarkroomState> s_done = Row.Change<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Pill.Done"), static room => room.Tooled(None));

    // --- [ISOLATION]

    public static (Widget Handles, Option<PictureKind> Picture) Of(WidgetState<DarkroomState> room, GradedFrame frame)
        => room.Value.View.Tool.Map(tool => tool switch {
            PictureTool.Part part => room.Value.Stack.Find(part.Effect).Map(effect => Part(room, frame, part, effect)).IfNone((Widget.Empty, None)),
            PictureTool.Vary vary => (room.Value.Stack.Find(vary.Effect).Map(effect => Vary(room, frame, vary.Setting, effect)).IfNone(Widget.Empty), None),
            PictureTool.Light or PictureTool.Strip or PictureTool.Stops or PictureTool.Compare or PictureTool.Frame
                or PictureTool.HuePick or PictureTool.Changes or PictureTool.Layers =>
                (Widget.Empty, None),
        }).IfNone((Widget.Empty, None));

    internal static DarkroomView Open(DarkroomState room, Effect effect)
        => DarkroomPanes.OpenTool(room, new PictureTool.Part(effect.Id, toSeq(PartBy.Items)
            .Filter(mode => Available(room, mode))
            .Find(mode => Mask(effect.Where).Layers.Exists(layer => Matches(mode, layer.Source)))
            .IfNone(() => toSeq(PartBy.Items).Find(mode => Available(room, mode)).IfNone(PartBy.Light))));

    internal static Fin<IO<Unit>> OpenVariation(DarkroomState room, Effect effect, Key setting)
        => BoundSettings(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting)).Bind(slots =>
            (Layers(effect, slots).IsEmpty && !HasMotion(effect, slots.Value.Key) && Mode(effect, slots) != VaryBy.Unlike
                ? Switched(effect, setting, VaryBy.Place, None)
                : effect).Map(next => when(next != effect, room.Apply(new EffectEdit.Replace(next))).As()
                    >> DarkroomState.Write(room.Document, view => view with { Tool = Some<PictureTool>(new PictureTool.Vary(effect.Id, setting)), Preview = None })));

    public static Coverage Toggled(Coverage current, PartBy mode, FrameSample sample)
        => Id(mode, sample).Fold(current, (held, id) => Owners(held, mode).Exists(owner => owner == id)
            ? new Coverage(held.Layers.Bind(layer => OwnerLayer(mode, layer)
                ? OwnerIds(layer.Source).Filter(owner => owner != id).Strict() switch {
                    { IsEmpty: true } => [],
                    var remaining => Seq(layer with { Source = OwnerSource(mode, remaining) }),
                }
                : Seq(layer)).Strict())
            : held.Layers.Find(layer => OwnerLayer(mode, layer)).Match(
                Some: layer => SetLayer(held, layer with { Source = OwnerSource(mode, OwnerIds(layer.Source).Add(id)) }, candidate => OwnerLayer(mode, candidate)),
                None: () => new Coverage(held.Layers.Add(new CoverageLayer(OwnerSource(mode, [id]))))));

    private static Option<Guid> Id(PartBy mode, FrameSample sample) => mode.Map(material: sample.Material, @object: sample.Object, light: None, distance: None);

    private static bool Matches(PartBy mode, CoverageSource source)
        => mode.Map(material: source is CoverageSource.Materials, @object: source is CoverageSource.Objects,
            light: source is CoverageSource.Light light && light.Channel == EdgeChannel.Luma, distance: source is CoverageSource.Distance);

    private static bool OwnerLayer(PartBy mode, CoverageLayer layer)
        => !layer.Inverted && !IsAmplitude(layer.Response) && Matches(mode, layer.Source) && layer.Source is CoverageSource.Materials or CoverageSource.Objects;

    private static Seq<Guid> OwnerIds(CoverageSource source)
        => source switch {
            CoverageSource.Materials materials => materials.Ids,
            CoverageSource.Objects objects => objects.Ids,
            CoverageSource.Ramp or CoverageSource.Shape or CoverageSource.Clouds or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Light
                or CoverageSource.Color or CoverageSource.Peaks or CoverageSource.Sky or CoverageSource.Distance or CoverageSource.Elevation or CoverageSource.Facing
                or CoverageSource.Subject => [],
        };

    private static CoverageSource OwnerSource(PartBy mode, Seq<Guid> ids)
        => mode == PartBy.Material ? new CoverageSource.Materials(ids) : new CoverageSource.Objects(ids);

    private static Seq<Guid> Owners(Coverage coverage, PartBy mode)
        => coverage.Layers.Filter(layer => OwnerLayer(mode, layer)).Bind(static layer => OwnerIds(layer.Source)).Distinct().Strict();

    private static Coverage Mask(Coverage coverage) => new(coverage.Layers.Filter(static layer => !IsAmplitude(layer.Response)).Strict());

    private static Option<(UnitPoint Point, FrameSample Sample)> At(WidgetState<DarkroomState> room)
        => from session in room.Session
           from spot in session.Spot
           from point in room.Value.Picture.Projected(spot)
           from sample in room.Value.Picture.Sample(point)
           select (point, sample);

    private static (Widget Handles, Option<PictureKind> Picture) Part(WidgetState<DarkroomState> room, GradedFrame frame, PictureTool.Part tool, Effect effect)
        => tool.By == PartBy.Light ? (LightBar(frame.Camera.Sheet, room.Of(PartLight(RhinoQuantities.Of(room.Document).Culture, effect.Id))),
                Mask(effect.Where).Layers.Find(static layer => Matches(PartBy.Light, layer.Source)).Map<PictureKind>(layer =>
                    new PictureKind.Isolated(room.Value.EffectiveStack, new Coverage(layer), DimOutside: true, s_outline))
                    || Some<PictureKind>(new PictureKind.Graded(room.Value.EffectiveStack)))
            : tool.By == PartBy.Distance && Available(room.Value, PartBy.Distance)
                ? (FloorLines(frame, room.Of(PartDistance(RhinoQuantities.Of(room.Document).Culture, effect.Id)),
                    (at, _) => PartDistanceText(RhinoQuantities.Of(room.Document), DistanceLayer(effect.Where), at)), None)
            : Available(room.Value, tool.By) ? Picking(room, frame, tool.By, effect) : (Widget.Empty, None);

    private static (Widget Handles, Option<PictureKind> Picture) Picking(WidgetState<DarkroomState> room, GradedFrame frame, PartBy mode, Effect effect) {
        Option<(UnitPoint Point, FrameSample Sample, Guid Owner)> hover =
            from hit in At(room)
            from owner in Id(mode, hit.Sample)
            select (hit.Point, hit.Sample, owner);
        Seq<Guid> owners = (Owners(effect.Where, mode) + hover.Map(static hit => hit.Owner).ToSeq()).Distinct().Strict();
        Widget handles = hover.Map(hit => {
            Coverage next = Toggled(effect.Where, mode, hit.Sample);
            string heading = DarkroomWords.Undo(new EffectEdit.Replace(effect with { Where = next }), room.Value.Stack,
                room.Document, RhinoQuantities.Of(room.Document));
            Point3d at = frame.Camera.Sheet.PointAt((float)hit.Point.X, 1d - (float)hit.Point.Y);
            Option<Guid> context = mode == PartBy.Material ? hit.Sample.Object : hit.Sample.Material;
            string detail = string.Join(", ", context.Map(room.Value.OwnerName).ToSeq() + hit.Sample.Distance.Map(depth => Distance(room.Value, depth)).ToSeq());
            Readout owner = ((Readout)room.Value.OwnerName(hit.Owner)).Weighted(Rhino.DocObjects.Font.FontWeight.Semibold);
            Readout plate = detail.Length is 0 ? owner : owner + (Readout)$"\n{detail}";
            return DarkroomModel.Surface(frame.Camera.Sheet, room.Press(heading, state =>
                    state.Edited(effect.Id, current => current with { Where = Toggled(current.Where, mode, hit.Sample) })))
                + new WidgetPart(new Primitive.Grip(at) { Marker = GripUserInterfaceObjectShape.Circle }) { Role = WidgetRole.Handle }
                + new WidgetPart(new Primitive.Label(plate, at) { Places = LabelPlace.Beside }) {
                    Role = WidgetRole.Label,
                };
        }).IfNone(Widget.Empty);
        return (handles, Some<PictureKind>(owners.IsEmpty ? new PictureKind.Graded(room.Value.EffectiveStack)
            : new PictureKind.Isolated(room.Value.EffectiveStack, OwnerSource(mode, owners), DimOutside: true, s_outline)));
    }

    private static Fin<DarkroomState> PartMode(DarkroomState room, PictureTool.Part tool)
        => (tool.By == PartBy.Light
                ? room.Edited(tool.Effect, static effect => effect with { Where = SetMaskLayer(effect.Where, LightLayer(effect.Where)) })
                : tool.By == PartBy.Distance
                    ? room.Edited(tool.Effect, static effect => effect with { Where = SetMaskLayer(effect.Where, DistanceLayer(effect.Where)) })
                    : room)
            .Map(next => next.Tooled(Some<PictureTool>(tool)));

    // --- [WORDS]

    public static Seq<Row<DarkroomState>> Words(DarkroomState room)
        => room.View.Tool.Bind(tool => tool switch {
            PictureTool.Part part => room.Stack.Find(part.Effect).Map(effect => PartWords(room, part, effect)),
            PictureTool.Vary vary => room.Stack.Find(vary.Effect).Map(effect => VaryWords(room, vary, effect)),
            PictureTool.Light or PictureTool.Strip or PictureTool.Stops or PictureTool.Compare or PictureTool.Frame
            or PictureTool.HuePick or PictureTool.Changes or PictureTool.Layers => None,
        }).IfNone([]);

    private static Seq<Row<DarkroomState>> PartWords(DarkroomState room, PictureTool.Part tool, Effect effect) {
        Coverage mask = Mask(effect.Where);
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        CoverageLayer light = LightLayer(effect.Where);
        Seq<Row<DarkroomState>> modes = toSeq(PartBy.Items).Filter(mode => Available(room, mode))
            .Map(Row<DarkroomState> (mode) => Row.Change<DarkroomState>(DarkroomWords.Write(LocalText.Culture,
                mode.Map(material: "Part.Material", @object: "Part.Object", light: "Pill.Light",
                    distance: "Pill.Distance")), state => PartMode(state, tool with { By = mode })) with {
                Emphasis = mode == tool.By ? Emphasis.Primary : Emphasis.Standard,
            });
        Seq<Row<DarkroomState>> brighter = tool.By == PartBy.Light
            ? [Row.Change<DarkroomState>(Title(room, new Coverage(light with { Inverted = !light.Inverted })),
                state => state.Edited(effect.Id, static current => {
                    CoverageLayer held = LightLayer(current.Where);
                    return current with { Where = SetMaskLayer(current.Where, held with { Inverted = !held.Inverted }) };
                }))]
            : [];
        return [
            Words(nameof(PictureTool.Part), tool.By == PartBy.Distance && mask.Layers.Exists(static layer => layer.Source is CoverageSource.Distance)
                    ? effect.Kind.Name : DarkroomWords.Write(culture, "Part.Title", ("effect", effect.Kind.Name)),
                Some(mask.Layers switch {
                    [] => DarkroomWords.Write(culture, "Part.Prompt"),
                    [{ Inverted: false, Source: CoverageSource.Materials { Ids.Count: > 2 and var count } }]
                        => DarkroomWords.Write(culture, "Part.Materials", ("count", count)),
                    [{ Inverted: false, Source: CoverageSource.Objects { Ids.Count: > 2 and var count } }]
                        => DarkroomWords.Write(culture, "Part.Objects", ("count", count)),
                    _ => Title(room, mask),
                })),
            .. modes,
            .. brighter,
            Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Part.Whole"), state => Leaving(state,
                effect.Id, static current => current with { Where = new Coverage(current.Where.Layers.Filter(static layer => IsAmplitude(layer.Response)).Strict()) })),
            s_done,
        ];
    }

    private static Display<DarkroomState> Words(string key, string label, Option<string> detail)
        => Row.Show<DarkroomState>(key, _ => new View.Flex(PhysicalAxis.Horizontal,
            Seq<View>(new View.Text(label) { Role = TypeRole.Label }) + detail.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }).ToSeq()) {
            Align = UnitPoint.Center,
            Gap = Gap.Inner,
            Style = new(StyleRole.Button),
        });

    private static Seq<Row<DarkroomState>> VaryWords(DarkroomState room, PictureTool.Vary tool, Effect effect) {
        Option<Variation> setting = BoundSettings(effect, tool.Setting);
        VaryBy mode = setting.Map(slots => Mode(effect, slots)).IfNone(VaryBy.Place);
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        Option<Queue.Series> series = room.Chosen.Bind(static entry => entry.Series).Filter(static take => take.Count > 1 && take.Rate is > 0d and < double.PositiveInfinity);
        Option<NodaTime.Duration> length = series.Map(static take => NodaTime.Duration.FromSeconds((take.Count - 1d) / take.Rate));
        Option<UnitsNet.Length> depth = room.Picture.Sample(room.View.Spot).Bind(static result => result.Distance);
        Seq<Property<Effect, float>> scatter = ScatterSettings(effect, tool.Setting);
        Option<string> range = setting.Bind(slots => Range(effect, slots, format));
        Seq<Row<DarkroomState>> frames = (from take in series
                                          from keys in setting.Bind(slots => KeysAt(effect, slots.Value.Key))
                                          select EndpointRows(effect.Id, tool.Setting).Add(FrameTrack(tool.Setting, take.Count, take.Rate, keys))).IfNone([]);
        Option<string> Refusal(VaryBy choice) => (choice == VaryBy.Frames && length.IsNone, choice == VaryBy.Distance && !Available(room, PartBy.Distance)) switch {
            (true, _) => Some(DarkroomWords.Write(format.Culture, "Refusal.Vary.Single")),
            (_, true) => Some(DarkroomWords.Write(format.Culture, "Refusal.Vary.Depth")),
            _ => None,
        };
        return [
            Words(nameof(PictureTool.Vary), string.Join(' ', effect.Kind.Name, setting.Map(static slots => slots.Value.Name).IfNone(tool.Setting.Identifier)), range),
            .. toSeq(VaryBy.Items).Filter(choice => choice != VaryBy.Unlike || !scatter.IsEmpty)
                .Map(Row<DarkroomState> (choice) => {
                    Option<string> refusal = Refusal(choice);
                    return Row.Change<DarkroomState>(DarkroomWords.Write(format.Culture,
                        choice.Map(place: "Vary.Place", distance: "Pill.Distance", light: "Pill.Light", patches: "Vary.Patches", frames: "Vary.Frames", unlike: "Vary.Unlike")),
                        state => refusal.Match<Fin<DarkroomState>>(Some: static reason => Error.New(reason),
                            None: () => state.Edited(effect.Id, current => Switched(current, tool.Setting, choice, depth, length)))) with {
                        Emphasis = choice == mode ? Emphasis.Primary : Emphasis.Standard,
                        Help = refusal,
                    };
                }),
            .. mode == VaryBy.Unlike ? ScatterRows(effect.Id, scatter) : mode == VaryBy.Frames ? frames : [],
            Row.Change<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Vary.Swap"), state => state.Edited(effect.Id, current => Swapped(current, tool.Setting))) with {
                Shown = _ => range.IsSome && mode != VaryBy.Unlike && (mode != VaryBy.Frames || length.IsSome),
            },
            Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Vary.One"), state => Leaving(state, effect.Id, current => Flattened(current, tool.Setting))),
            s_done,
        ];
    }

    private static bool Available(DarkroomState room, PartBy mode)
        => mode.Map(material: Some(GuideRole.MaterialId), @object: Some(GuideRole.ObjectId), light: None, distance: Some(GuideRole.Depth))
            .ForAll(role => room.Picture.Frame.Exists(frame => frame.Channels.Exists(channel => channel == role.Channel)));

    internal static string Title(DarkroomState room, Coverage coverage, bool brief = false)
        => Mask(coverage) switch {
            { Layers: [CoverageLayer { Source: CoverageSource.Distance distance } edge] }
                when (float)distance.Far.Meters <= float.BitIncrement((float)distance.Near.Meters)
                => PartDistanceText(RhinoQuantities.Of(room.Document), edge, distance.Near),
            var mask => mask.Title(id => Some(room.OwnerName(id)), length => Distance(room, length), brief),
        };

    private static string PartDistanceText(QuantityFormat format, CoverageLayer layer, UnitsNet.Length at)
        => DarkroomWords.Write(format.Culture, layer.Inverted ? "Part.WithinDistance" : "Part.BeyondDistance",
            ("distance", format.Write(s_distance.Notation, at.Meters.ToDouble())));

    private static string Distance(DarkroomState room, UnitsNet.Length at) => RhinoQuantities.Of(room.Document).Write(s_distance.Notation, at.Meters.ToDouble());

    private static Fin<IO<Unit>> Leaving(DarkroomState room, Guid id, Func<Effect, Fin<Effect>> edit)
        => room.Stack.Find(id).ToFin(Fault.Of(DarkroomReason.Missing, id)).Bind(edit).Map(next =>
            room.Apply(new EffectEdit.Replace(next)) >> DarkroomState.Write(room.Document, static view => view with { Tool = None, Preview = None }));

    // --- [VARIATION]

    internal static bool Offers(Effect effect, Key setting) => effect.Kind.Mixes && BoundSettings(effect, setting).Exists(slots => Number(slots.Value, effect).IsSome);

    public static VaryBy DerivedMode(Effect effect, Key setting) => BoundSettings(effect, setting).Map(slots => Mode(effect, slots)).IfNone(VaryBy.Place);

    private static VaryBy Mode(Effect effect, Variation slots)
        => HasMotion(effect, slots.Value.Key) ? VaryBy.Frames : Layers(effect, slots).Head.Map(static layer => layer.Source switch {
            CoverageSource.Distance => VaryBy.Distance,
            CoverageSource.Light => VaryBy.Light,
            CoverageSource.Clouds => VaryBy.Patches,
            CoverageSource.Ramp or CoverageSource.Shape or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Color or CoverageSource.Peaks
                or CoverageSource.Elevation or CoverageSource.Sky or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject =>
                VaryBy.Place,
        }).IfNone(() => ScatterSettings(effect, slots.Value.Key).Exists(field => field.Read(effect).Exists(static value => value is not 0f)) ? VaryBy.Unlike : VaryBy.Place);

    private static Option<string> Range(Effect effect, Variation slots, QuantityFormat format)
        => EndValues(effect, slots).Map(ends => {
            Scale scale = ScaleOf(slots.Value, effect);
            return DarkroomWords.Write(format.Culture, "Vary.Range", ("low", format.Write(scale.Notation, double.Min(ends.First, ends.Second))),
                ("high", format.Write(scale.Notation, double.Max(ends.First, ends.Second))));
        });

    internal static Fin<Effect> Switched(Effect effect, Key setting, VaryBy mode, Option<UnitsNet.Length> spotDepth, Option<NodaTime.Duration> duration = default)
        => from slots in BoundSettings(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting))
           from value in Number(slots.Value, effect).ToFin(Fault.Of(UIReason.Unfit, setting))
           from next in Transition(effect, slots, mode, value, spotDepth, duration)
           select next;

    private static Fin<Effect> Transition(Effect effect, Variation slots, VaryBy mode, double value, Option<UnitsNet.Length> depth, Option<NodaTime.Duration> duration) {
        Key key = slots.Value.Key;
        Seq<CoverageLayer> layers = Layers(effect, slots);
        Option<CoverageLayer> prior = layers.Head;
        VaryBy active = Mode(effect, slots);
        Option<(double First, double Second)> ends = EndValues(effect, slots);
        Effect still = effect with { Motions = effect.Motions.Filter(motion => motion.Setting != key).Strict() };
        return active == mode && (prior.Exists(layer => mode != VaryBy.Place || layer.Source is CoverageSource.Ramp)
                || KeysAt(effect, key).IsSome || mode == VaryBy.Unlike)
            ? effect
            : (active == VaryBy.Unlike ? ClearScatter(still, key) : still).Bind(mode.Map<Func<Effect, Fin<Effect>>>(
                place: unkeyed => Covered(unkeyed, slots, prior, CoverageSource.Ramp.Default),
                distance: unkeyed => Covered(unkeyed, slots, prior, depth.Filter(at => at > UnitsNet.Length.FromMeters(2d))
                    .Map(at => new CoverageSource.Distance(at / 2d, at * 1.5d)).IfNone(CoverageSource.Distance.Default)),
                light: unkeyed => Covered(unkeyed, slots, prior, CoverageSource.Light.Default with { Levels = new LevelRange(LightAt(-2d), LightAt(2d)) }),
                patches: unkeyed => Covered(unkeyed, slots, prior, CoverageSource.Clouds.Default),
                frames: unkeyed => duration.ToFin(Fault.Of(UIReason.Unfit, DarkroomWords.Write(LocalText.Culture, "Refusal.Vary.Single"))).Bind(end => Cleared(unkeyed, slots)
                    .Map(clear => clear with {
                        Motions = clear.Motions.Add(new Rasm.Imaging.Effects.Motion(key, new MotionCurve.Keys([
                            new MotionKey(NodaTime.Duration.Zero, ends.Map(static pair => pair.First)
                                .IfNone(() => ScaleOf(slots.Value, effect).Nearest(value * Lower(effect, slots, layers)).At), Easing.Linear),
                            new MotionKey(end, ends.Map(static pair => pair.Second).IfNone(value), Easing.Linear),
                        ]))),
                    })),
                unlike: unkeyed => Cleared(unkeyed, slots).Bind(clear => ScatterSettings(clear, key).FoldM(clear, static (current, property) =>
                    property.Read(current).Exists(static held => held is not 0f) ? current : property.Written(current, 1f)).As())))
                .Bind(next => active == VaryBy.Frames && mode != VaryBy.Unlike ? ends.Map(pair => WrittenEnds(next, slots, pair)).IfNone(next) : next);
    }

    internal static Fin<Effect> Flattened(Effect effect, Key setting)
        => BoundSettings(effect, setting).Match(
            Some: slots => {
                bool scatter = Mode(effect, slots) == VaryBy.Unlike;
                Effect unkeyed = effect with { Motions = effect.Motions.Filter(motion => motion.Setting != slots.Value.Key).Strict() };
                return Cleared(unkeyed, slots).Bind(clear => scatter ? ClearScatter(clear, setting) : clear);
            },
            None: () => effect);

    private static Fin<Effect> ClearScatter(Effect effect, Key setting)
        => ScatterSettings(effect, setting).FoldM(effect, static (current, property) => property.Written(current, 0f)).As();

    private static Fin<Effect> Swapped(Effect effect, Key setting)
        => BoundSettings(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting))
            .Bind(slots => KeysAt(effect, slots.Value.Key).Match(
               Some: keys => effect with {
                   Motions = effect.Motions.Map(motion => motion.Setting == slots.Value.Key
                   ? motion with { Curve = keys with { Points = keys.Points.Zip(keys.Points.Rev(), static (point, other) => point with { Value = other.Value }).Strict() } }
                   : motion).Strict(),
               },
               None: () => Put(effect, slots, new Coverage(Layers(effect, slots).Map(static layer => layer with { Inverted = !layer.Inverted }).Strict()))));

    private static Option<MotionCurve.Keys> KeysAt(Effect effect, Key key)
        => effect.Motions.Find(motion => motion.Setting == key && motion.Curve is MotionCurve.Keys { Points.Count: >= 2 })
            .Bind(static motion => motion.Curve is MotionCurve.Keys keys ? Some(keys) : None);

    private static bool HasMotion(Effect effect, Key key) => effect.Motions.Exists(motion => motion.Setting == key);

    private static float Lower(Effect effect, Variation slots, Seq<CoverageLayer> layers)
        => slots.Least.Bind(least => least.Read(effect)).IfNone(() => layers.Head
            .Map(static layer => float.Min((float)layer.Response.At(Fraction.MinValue), (float)layer.Response.At(Fraction.MaxValue))).IfNone(0f));

    private static bool Reversed(CoverageLayer layer, Variation slots) => layer.Inverted != (slots.Follows.IsNone && layer.Response.At(Fraction.MinValue) > layer.Response.At(Fraction.MaxValue));

    private static Fin<Effect> Covered(Effect effect, Variation slots, Option<CoverageLayer> prior, CoverageSource source)
        => slots.Follows.IsSome
            ? Put(effect, slots, new Coverage(prior.Map(layer => layer with { Source = source }).IfNone(() => new CoverageLayer(source))))
            : Curve(Lower(effect, slots, Layers(effect, slots))).Bind(response => Put(effect, slots, new Coverage(prior
                .Map(layer => layer with { Source = source, Response = response, Inverted = Reversed(layer, slots) })
                .IfNone(() => new CoverageLayer(source) { Response = response }))));

    private static Fin<ToneCurve> Curve(float low)
        => ToneCurve.Validated([
            new UnitPoint(Fraction.MinValue, Fraction.Clamped(low)),
            new UnitPoint(Fraction.Half, Fraction.Clamped(float.Lerp(low, 1f, (float)Fraction.Half))),
            UnitPoint.BottomTrailing,
        ]);

    private static bool IsAmplitude(ToneCurve curve)
        => curve.Knots is [{ X: var start, Y: var first }, { X: var middle, Y: var mid }, { X: var end, Y: var last }]
            && start == Fraction.MinValue && middle == Fraction.Half && end == Fraction.MaxValue
            && (first == Fraction.MaxValue || last == Fraction.MaxValue)
            && mid == Fraction.Clamped(float.Lerp((float)first, (float)last, (float)middle));

    private static Seq<CoverageLayer> Layers(Effect effect, Key setting) => BoundSettings(effect, setting).Map(slots => Layers(effect, slots)).IfNone([]);

    private static Seq<CoverageLayer> Layers(Effect effect, Variation slots)
        => slots.Follows.Match(
            Some: follows => follows.Read(effect).Flatten().Map(static value => value.Layers).IfNone([]),
            None: () => effect.Where.Layers.Filter(static layer => IsAmplitude(layer.Response)));

    private static Fin<Effect> Put(Effect effect, Variation slots, Coverage next)
        => slots.Follows.Match(
            Some: follows => follows.Written(effect, next.Layers.IsEmpty ? None : Some(next)),
            None: () => next.Layers.Traverse(static layer => layer.Inverted
                ? ToneCurve.Validated(layer.Response.Knots.Rev().Map(static knot => knot with { X = knot.X.Complement }))
                    .Map(curve => layer with { Response = curve, Inverted = false })
                : layer).As().Map(layers => effect with {
                    Where = new Coverage(effect.Where.Layers.Filter(static layer => !IsAmplitude(layer.Response)) + layers),
                }));

    private static Fin<Effect> Cleared(Effect effect, Variation slots) => Put(effect, slots, Coverage.Whole).Bind(clear => slots.Least.Map(least => least.Written(clear, 0f)).IfNone(clear));

    // --- [SETTINGS]

    private sealed record Variation(Property<Effect> Value) {
        public Option<Property<Effect, Option<Coverage>>> Follows { get; init; }
        public Option<Property<Effect, float>> Least { get; init; }
    }

    private static Option<Variation> BoundSettings(Effect effect, Key setting)
        => effect.Read(new Settings(setting)) || effect.Kind.Main.Filter(main => main.Key == setting).Map(static main => new Variation(main));

    private static class SettingsCache<T> where T : class, IEffect<T> {
        internal static readonly Func<(Type State, Key Setting), Option<Variation>> s_members =
            memoUnsafe(static ((Type State, Key Setting) key) => StateShape.Of(key.State).Read(new VariationShape<T>(key.Setting)));
    }

    private sealed record Settings(Key Setting) : EffectReader<Option<Variation>> {
        public override Option<Variation> Read<T>(Effect<T> effect) => SettingsCache<T>.s_members((effect.State.GetType(), Setting));
    }

    private sealed record VariationShape<T>(Key Setting) : IShapeReader<Option<Variation>> where T : class, IEffect<T> {
        public Option<Variation> Read<TCase>() where TCase : notnull {
            Option<Seq<Key>> parent = Property.Derived<TCase>()
                .Choose(property => property is Property<TCase, Option<Coverage>> { Key: Key.Path { Segments: var path } } && path.Last == Some(s_follows)
                    ? Some(toSeq(path.Take(path.Count - 1)))
                    : None)
                .Find(path => Setting == Parent(path) || Setting == s_value.Under(Parent(path)));
            return parent.Bind(path => {
                Key value = s_value.Under(new Key.Path(path));
                return Property.Derived<TCase>().Find(property => property.Key == value)
                    .Map(property => new Variation(property.Open(new Lift<T, TCase>(property))) {
                        Follows = Some(Lifted<T, TCase, Option<Coverage>>(Property.Of<TCase, Option<Coverage>>(path.Add(s_follows)))),
                        Least = Some(Lifted<T, TCase, float>(Property.Of<TCase, float>(path.Add(s_least)))),
                    });
            }) || Property.Derived<TCase>().Find(property => property.Key == Setting || s_value.Under(property.Key) == Setting).Bind(property => property switch {
                Property<TCase, Option<Varying<float>>> number => Some(OptionalVariation(number)),
                Property<TCase, Option<Varying<ShortSideLength>>> length => Some(OptionalVariation(length)),
                _ => None,
            });
        }

        private static Variation OptionalVariation<TCase, TValue>(Property<TCase, Option<Varying<TValue>>> selected) where TCase : notnull where TValue : notnull
            => new(Focused(selected, Property.Of(static (Varying<TValue> value) => value.Value))) {
                Follows = Some(Focused(selected, Property.Of(static (Varying<TValue> value) => value.Follows))),
                Least = Some(Focused(selected, Property.Of(static (Varying<TValue> value) => value.Least))),
            };

        private static Property<Effect, TMember> Focused<TCase, TValue, TMember>(
            Property<TCase, Option<Varying<TValue>>> selected, Property<Varying<TValue>, TMember> member)
            where TCase : notnull where TValue : notnull where TMember : notnull
            => Lifted<T, TCase, TMember>(member.Under<TCase>(state => selected.Read(state).Flatten(),
                (state, next) => selected.Written(state, Some(next))) with { Key = member.Key.Under(selected.Key), Name = selected.Name });

        private static Key Parent(Seq<Key> path) => path.Count is 1 ? path[0] : new Key.Path(path);
    }

    private sealed record Lift<T, TCase>(Property<TCase> Property) : IShapeReader<Property<Effect>>
        where T : class, IEffect<T> where TCase : notnull {
        public Property<Effect> Read<TValue>() where TValue : notnull
            => Property is Property<TCase, TValue> value ? Lifted<T, TCase, TValue>(value) : Fault.Of(UIReason.Derived, Property.Key).Throw<Property<Effect>>();
    }

    private static Property<Effect, TValue> Lifted<T, TCase, TValue>(Property<TCase, TValue> property)
        where T : class, IEffect<T> where TCase : notnull where TValue : notnull
        => property.Under<Effect>(
            static effect => effect is Effect<T> { State: TCase state } ? Some(state) : None,
            static (effect, state) => effect is Effect<T> typed && state is T next
                ? typed with { State = next }
                : Fault.Of(UIReason.Unfit, effect.Kind));

    private static Seq<Property<Effect, float>> ScatterSettings(Effect effect, Key setting) => effect.Read(new ScatterReader(setting));

    private sealed record ScatterReader(Key Setting) : EffectReader<Seq<Property<Effect, float>>> {
        public override Seq<Property<Effect, float>> Read<T>(Effect<T> effect)
            => effect.State is Starfield or ParticleField or FilmDamage
                ? ReadFields(toSeq(Property.Derived<T>().OfType<Property<T, float>>())
                    .Choose(static field => field.Key is Key.Path { Segments: var path }
                        && (path.Last == Some<Key>(new Key.Named(nameof(Scatter.Growth))) || path.Last == Some<Key>(new Key.Named(nameof(Scatter.Rise))))
                        ? Some((Owner: (Key)new Key.Path(toSeq(path.Take(path.Count - 1))), Field: field))
                        : None).Strict())
                : [];

        private Seq<Property<Effect, float>> ReadFields<T>(Seq<(Key Owner, Property<T, float> Field)> fields) where T : class, IEffect<T>
            => (fields.Find(row => Setting.Within(row.Owner)) || fields.Head)
                .Map(row => fields.Filter(field => field.Owner == row.Owner).Map(static field => Lifted<T, T, float>(field.Field))).IfNone([]);
    }

    private static Option<double> Number(Property<Effect> property, Effect effect) => property.Open(new NumberReader(property, effect));

    private sealed record NumberReader(Property<Effect> Property, Effect Effect) : IShapeReader<Option<double>> {
        public Option<double> Read<T>() where T : notnull => Property is Property<Effect, T> typed ? typed.Read(Effect).Bind(Domain.Number) : None;
    }

    private static string Said(Property<Effect> property, Effect effect, double value, QuantityFormat format) => format.Write(ScaleOf(property, effect).Notation, value);

    private static Scale ScaleOf(Property<Effect> property, Effect effect) => property.Open(new ScaleReader(property, effect));

    private sealed record ScaleReader(Property<Effect> Property, Effect Effect) : IShapeReader<Scale> {
        public Scale Read<T>() where T : notnull => Property is Property<Effect, T> typed && typed.Domain(Effect) is Domain<T>.Measured { Scale: var scale } ? scale : Scale.Free;
    }

    // --- [VIEWPORT]

    private static Widget Vary(WidgetState<DarkroomState> room, GradedFrame frame, Key setting, Effect effect)
        => Layers(effect, setting).Head.Map(layer => layer.Source switch {
            CoverageSource.Ramp ramp => Ramp(room, frame.Camera.Sheet, effect, setting, ramp),
            CoverageSource.Distance range when Available(room.Value, PartBy.Distance) => FloorLines(frame, room.Of(EffectValue(effect.Id, setting, nameof(CoverageSource.Distance), s_distance,
                current => Some(DistanceEnds(PickedLayer(current, setting, range))),
                (current, pair) => RoutedDistance(current, setting, pair, range))),
                (at, first) => DarkroomWords.Write(LocalText.Culture, "Vary.AtDistance", ("value",
                    EndText(room.Value, effect, setting, first)), ("distance", Distance(room.Value, at)))),
            CoverageSource.Light light => Lights(room, frame.Camera.Sheet, effect.Id, setting, light),
            CoverageSource.Clouds clouds => Patches(room, frame.Camera.Sheet, effect.Id, setting, clouds),
            CoverageSource.Shape or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Color or CoverageSource.Peaks or CoverageSource.Elevation or CoverageSource.Distance
                or CoverageSource.Sky or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject => Widget.Empty,
        }).IfNone(Widget.Empty);

    private static Widget Ramp(WidgetState<DarkroomState> room, Rectangle3d sheet, Effect effect, Key setting, CoverageSource.Ramp initial) {
        Bound<UnitLine> line = room.Of(EffectValue(effect.Id, setting, DarkroomWords.Write(RhinoQuantities.Of(room.Document).Culture, "Vary.Place"), Scale.Free,
            current => Some(PickedLayer(current, setting, initial).Source is CoverageSource.Ramp ramp ? ramp.Along : initial.Along),
            (current, along) => PutSource(current, setting, layer => layer with { Source = new CoverageSource.Ramp(along) }, initial)));
        UnitLine place = line.Value.IfNone(initial.Along);
        Point3d first = On(sheet, place.From);
        Point3d last = On(sheet, place.To);
        Seq<Fraction> divisions = Fraction.Partition(9);
        Rail rail = new(new Primitive.Path(first, last), 0d, 1d);
        bool firstStrong = BoundSettings(effect, setting).Bind(slots => EndValues(effect, slots)).Exists(ends => double.Abs(ends.First) > double.Abs(ends.Second));
        Bound<UnitPoint> Handle(bool from) => line.Focused(held => Some(from ? held.From : held.To), (held, point) => (from, point) switch {
            (true, _) when point != held.To => held with { From = point },
            (false, _) when point != held.From => held with { To = point },
            _ => held,
        }) with { Key = new Key.Named(from ? nameof(UnitLine.From) : nameof(UnitLine.To)).Under(line.Key) };
        Vector3d run = last - first;
        Widget axis = run.IsTiny() ? Widget.Empty : RampGuide(sheet, place)
            + new WidgetPart(new Primitive.Path(first, last)) { Role = WidgetRole.Line }
            + new WidgetPart(new Primitive.Ruler(rail, [new Graduation(1d / (divisions.Count - 1), Scale.Percent.Notation) {
                Marks = divisions.Map(static at => (Scalar)(float)at),
            }]) { Labeled = false, Side = RulerSide.Both, Major = 4d, Ends = true }) { Role = WidgetRole.Tick };
        return axis + RampGrip(sheet, Handle(from: true), firstStrong)
            + RampGrip(sheet, Handle(from: false), !firstStrong)
            + ViewEnds(room, sheet, effect.Id, setting, place);
    }

    private static Point3d On(Rectangle3d sheet, UnitPoint point) => sheet.PointAt((float)point.X, 1d - (float)point.Y);

    private static Handle RampGrip(Rectangle3d sheet, Bound<UnitPoint> point, bool strong)
        => sheet.Point(point).Gripped(grip => grip with {
            Primitives = [new Primitive.Grip(ScalarPoint.Origin) { Marker = GripUserInterfaceObjectShape.Circle }],
            Style = new WidgetStyle { Fill = Some<WidgetPaint>(strong ? s_outline : s_shade), Stroke = Some<WidgetPaint>(s_outline) },
        });

    private static Widget RampGuide(Rectangle3d sheet, UnitLine place) {
        double dx = ((float)place.From.Y - (float)place.To.Y) * sheet.Height / sheet.Width;
        double dy = ((float)place.To.X - (float)place.From.X) * sheet.Width / sheet.Height;
        return new Widget(Seq(place.From, place.To).Map(point => {
            double x = (float)point.X;
            double y = (float)point.Y;
            Interval across = Span(x, dx);
            Interval down = Span(y, dy);
            Point3d End(double at) => sheet.PointAt(double.Clamp(x + dx * at, 0d, 1d), 1d - double.Clamp(y + dy * at, 0d, 1d));
            return new WidgetPart(new Primitive.Path(End(double.Max(across.T0, down.T0)), End(double.Min(across.T1, down.T1)))) {
                Role = WidgetRole.Guide,
                Style = new WidgetStyle { Stroke = Some<WidgetPaint>(s_outline) },
            };
        }));
    }

    private static Interval Span(double at, double run)
        => run switch {
            > 0d => new Interval(-at / run, (1d - at) / run),
            < 0d => new Interval((1d - at) / run, -at / run),
            _ => new Interval(double.NegativeInfinity, double.PositiveInfinity),
        };

    private static Widget ViewEnds(WidgetState<DarkroomState> room, Rectangle3d sheet, Guid id, Key setting, UnitLine line)
        => Monoid.combine(Seq(line.From, line.To).Map((point, index) => {
            Bound<double> value = room.Of(Endpoint(id, setting, index));
            Point3d at = sheet.PointAt((float)point.X, 1d - (float)point.Y);
            Plane plane = sheet.Plane with { Origin = at };
            Readout field = new(new ReadoutRun.Field(value, value.Domain is Domain<double>.Measured measured ? measured.Scale.Notation : Scale.Free.Notation));
            return (Widget)new WidgetPart(new Primitive.Label(field, new ScalarPoint(0d, 15d, 0d)) { Places = LabelPlace.Beside }) {
                Role = WidgetRole.Label,
                Frame = new PartFrame.Sized(plane),
                Readout = Some(field),
                Step = value,
                Input = new PartInput.Hold(new Drag(new Rasm.RhinoCommon.Widgets.Motion.Translate(value, new Plane(at, sheet.Plane.XAxis), Axes.Z))),
            };
        }));

    private static Seq<Row<DarkroomState>> ScatterRows(Guid id, Seq<Property<Effect, float>> fields)
        => fields.Map(Row<DarkroomState> (property) => new Field<DarkroomState, float>(property.Under<DarkroomState>(
            room => room.Stack.Find(id),
            (room, next) => room.Stack.Applied(new EffectEdit.Replace(next)).Map(stack => room with { Stack = stack }))));

    private static Seq<Row<DarkroomState>> EndpointRows(Guid id, Key setting)
        => Seq<Row<DarkroomState>>(new Field<DarkroomState, double>(Endpoint(id, setting, 0)), new Field<DarkroomState, double>(Endpoint(id, setting, 1)));

    private static Field<DarkroomState, int> FrameTrack(Key setting, int count, double rate, MotionCurve.Keys keys)
        => Row.Of(static (DarkroomState state) => state.View.Moment) with {
            Control = new FieldForm<int>.Drawn(bound => {
                int last = count - 1;
                Key key = new Key.Named(nameof(VaryBy.Frames)).Under(setting);
                PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(0f, last).ThrowIfFail()));
                Seq<(int Frame, int Ordinal)> marks = keys.Points.Map((point, index) =>
                    (int.Clamp(int.CreateSaturating(double.Round(point.Time.TotalSeconds * rate, MidpointRounding.AwayFromZero)), 0, last), index));
                Lane<(int Frame, int Ordinal)> lane = new(key, "", marks) { Locked = true };
                Bound<Seq<Lane<(int Frame, int Ordinal)>>> lanes = new(key, bound.Name, Some(Seq(lane)), static _ => unitIO);
                return new Timeline<(int Frame, int Ordinal)>(plane, lanes, static mark => new Key.Ordinal((uint)mark.Ordinal),
                    Lens<(int Frame, int Ordinal), Cue>.New(static mark => new Cue.Point(mark.Frame) { Role = StyleRole.Mark }, static _ => static mark => mark)) {
                    Playhead = bound.Focused(static frame => Some((float)frame), (_, moved)
                        => int.Clamp(int.CreateSaturating(float.Round(moved, MidpointRounding.AwayFromZero)), 0, last)),
                    TrackHeight = Some<Metric>(new Metric.Points(23f)),
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(168f)), Sizing.Content),
                };
            }),
        };

    private static Property<DarkroomState, double> Endpoint(Guid id, Key setting, int index)
        => EffectValue(id, setting.Under(new Key.Ordinal((uint)index)), index is 0 ? "A" : "B", Scale.Free,
            effect => BoundSettings(effect, setting).Bind(slots => EndValues(effect, slots)).Map(pair => index is 0 ? pair.First : pair.Second),
            (effect, value) => from slots in BoundSettings(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting))
                               from prior in EndValues(effect, slots).ToFin(Fault.Of(UIReason.Unfit, setting))
                               from next in WrittenEnds(effect, slots, index is 0 ? (value, prior.Second) : (prior.First, value))
                               select next) with {
            Domain = room => new Domain<double>.Measured(room.Stack.Find(id).Bind(effect => BoundSettings(effect, setting)
                .Map(slots => ScaleOf(slots.Value, effect))).IfNone(Scale.Free)),
        };

    internal static Property<Effect, (double First, double Second)> Endpoints(Property<Effect> member)
        => new(member.Key, member.Name, effect => BoundSettings(effect, member.Key).Bind(slots => EndValues(effect, slots))) {
            Domain = effect => new Domain<(double First, double Second)>.Measured(ScaleOf(member, effect)),
            Write = Some<Func<Effect, (double First, double Second), Fin<Effect>>>((effect, ends) =>
                BoundSettings(effect, member.Key).ToFin(Fault.Of(DarkroomReason.Missing, member.Key)).Bind(slots => WrittenEnds(effect, slots, ends))),
        };

    private static Option<(double First, double Second)> EndValues(Effect effect, Variation slots) {
        Seq<CoverageLayer> layers = Layers(effect, slots);
        return KeysAt(effect, slots.Value.Key).Map(static keys => (First: keys.Points[0].Value, Second: keys.Points[keys.Points.Count - 1].Value))
            || (from layer in layers.Head
                from end in Number(slots.Value, effect)
                let start = end * Lower(effect, slots, layers)
                let reversed = Reversed(layer, slots)
                select (First: reversed ? end : start, Second: reversed ? start : end));
    }

    private static string EndText(DarkroomState room, Effect effect, Key setting, bool first)
        => (from slots in BoundSettings(effect, setting)
            from ends in EndValues(effect, slots)
            select Said(slots.Value, effect, first ? ends.First : ends.Second, RhinoQuantities.Of(room.Document))).IfNone(setting.Identifier);

    private static Fin<Effect> WrittenEnds(Effect effect, Variation slots, (double First, double Second) ends)
        => KeysAt(effect, slots.Value.Key).Match(
            Some: keys => {
                MotionCurve.Keys next = keys with {
                    Points = keys.Points.Map((point, index) => index switch {
                        0 => point with { Value = ends.First },
                        var at when at == keys.Points.Count - 1 => point with { Value = ends.Second },
                        _ => point,
                    }).Strict(),
                };
                return effect with {
                    Motions = effect.Motions.Map(motion => motion.Setting == slots.Value.Key ? motion with { Curve = next } : motion).Strict(),
                };
            },
            None: () => Amplitudes(effect, slots, ends.First, ends.Second));

    private static Fin<Effect> Amplitudes(Effect effect, Variation slots, double start, double end) {
        bool reversed = double.Abs(start) > double.Abs(end);
        double high = reversed ? start : end;
        float share = high is 0d ? 0f : (float)((reversed ? end : start) / high);
        return from changed in slots.Value.Changed(effect, _ => high).ToFin(Fault.Of(UIReason.Unfit, slots.Value.Key)).Bind(identity)
               let layers = Layers(changed, slots)
               let invert = layers.Head.Exists(layer => Reversed(layer, slots) != reversed)
               from varied in slots.Least.Match(
                   Some: least => least.Written(changed, share).Bind(next => Put(next, slots,
                       new Coverage(layers.Map(layer => layer with { Inverted = layer.Inverted != invert })))),
                   None: () => Fault.Unless(share >= 0f, UIReason.Range, share)
                       .Bind(_ => Curve(share)).Bind(response => Put(changed, slots, new Coverage(layers.Map(layer =>
                           layer with { Response = response, Inverted = reversed })))))
               select varied;
    }

    private static Widget Lights(WidgetState<DarkroomState> room, Rectangle3d sheet, Guid id, Key setting, CoverageSource.Light initial)
        => LightBar(sheet, Seq<(string Label, Func<LevelRange, float> Read)>(("A", static range => range.Low), ("B", static range => range.High))
            .Map((end, index) => room.Of(EffectValue(id, setting.Under(new Key.Ordinal((uint)index)), end.Label, LightStops,
            effect => Some(PickedLayer(effect, setting, initial).Source is CoverageSource.Light light ? StopsAt(end.Read(light.Levels)) : 0d),
            (effect, stops) => PutSource(effect, setting, layer => layer.Source is CoverageSource.Light light ? LightEnded(layer, light, index, stops) : layer, initial)))));

    private static CoverageLayer LightEnded(CoverageLayer layer, CoverageSource.Light light, int index, double stops) {
        (float, float) ends = index is 0 ? (LightAt(stops), light.Levels.High) : (light.Levels.Low, LightAt(stops));
        return layer with {
            Source = light with { Levels = new LevelRange(float.Min(ends.Item1, ends.Item2), float.Max(ends.Item1, ends.Item2)) },
            Inverted = layer.Inverted != (ends.Item1 > ends.Item2),
        };
    }

    internal static Widget LightBar(Rectangle3d sheet, params Seq<Bound<double>> values) {
        LineCurve rail = new(sheet.PointAt(0.22d, 0.2d), sheet.PointAt(0.78d, 0.2d));
        Seq<Graduation> graduations = [new Graduation(1d, Stops)];
        return new WidgetPart(new Primitive.Ruler(new Rail(rail, LightStops.Low.At, LightStops.High.At), graduations) { Ends = false }) { Role = WidgetRole.Tick }
            + Monoid.combine(values.Map(value => (Widget)Handles.Along(value, rail)));
    }

    private static Widget Patches(WidgetState<DarkroomState> room, Rectangle3d sheet, Guid id, Key setting, CoverageSource.Clouds initial) {
        Bound<float> size = room.Of(EffectValue(id, setting.Under(new Key.Named(nameof(NoiseSource.ScaleX))),
            DarkroomWords.Write(LocalText.Culture, "Vary.PatchSize"), Scale.Percent.Within(0.01d, 1d),
            effect => Some(PickedLayer(effect, setting, initial).Source is CoverageSource.Clouds clouds ? (float)clouds.Noise.ScaleX : (float)initial.Noise.ScaleX),
            (effect, next) => PutSource(effect, setting, layer => layer.Source switch {
                CoverageSource.Clouds { Noise: var noise } clouds when (float)noise.ScaleX is > 0f and var width
                    && next > 0f && (float)((double)next * (float)noise.ScaleY / width) is > 0f and var height
                    => ShortSideLength.TryCreate(next, out ShortSideLength? x, out Fault<ImagingReason>? fault)
                        && ShortSideLength.TryCreate(height, out ShortSideLength? y, out fault)
                        ? layer with { Source = clouds with { Noise = noise with { ScaleX = x, ScaleY = y } } }
                        : fault,
                CoverageSource.Clouds { Noise: var noise } => Fault.Of(ImagingReason.Range, (noise.ScaleX, noise.ScaleY, next)),
                CoverageSource.Ramp or CoverageSource.Shape or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Light or CoverageSource.Color
                    or CoverageSource.Peaks or CoverageSource.Sky or CoverageSource.Distance or CoverageSource.Elevation or CoverageSource.Facing
                    or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject => layer,
            }, initial)));
        Bound<float> softness = room.Of(EffectValue(id, setting.Under(new Key.Named(nameof(Octaves.Roughness))),
            DarkroomWords.Write(LocalText.Culture, "Vary.Softness"), Scale.Percent,
            effect => PickedLayer(effect, setting, initial).Source is CoverageSource.Clouds { Noise.Basis: NoiseBasis.Perlin perlin }
                ? Some(1f - perlin.Noise.Octaves.Roughness)
                : None,
            (effect, next) => PutSource(effect, setting, layer => layer.Source switch {
                CoverageSource.Clouds { Noise.Basis: NoiseBasis.Perlin { Noise: var noise } } clouds
                    => Octaves.TryCreate(noise.Octaves.Detail, 1f - next, noise.Octaves.Lacunarity, out Octaves? octaves, out Fault<ImagingReason>? fault)
                        && PerlinNoise.TryCreate(noise.Dimensions, octaves, noise.Distortion, noise.Fractal, noise.Offset, noise.Gain, out PerlinNoise? basis, out fault)
                        ? layer with { Source = clouds with { Noise = clouds.Noise with { Basis = new NoiseBasis.Perlin(basis) } } }
                        : fault,
                CoverageSource.Ramp or CoverageSource.Shape or CoverageSource.Clouds or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Light
                    or CoverageSource.Color or CoverageSource.Peaks or CoverageSource.Sky or CoverageSource.Distance or CoverageSource.Elevation
                    or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject => layer,
            }, initial)));
        Plane plane = sheet.Plane with { Origin = sheet.PointAt(0.5d, 0.5d) };
        return Handles.Radius(size, plane, 12d, 104d)
            + softness.Value.Map(_ => (Widget)Handles.Along(softness,
                new LineCurve(sheet.PointAt(0.4d, 0.27d), sheet.PointAt(0.6d, 0.27d)))).IfNone(Widget.Empty);
    }

    // --- [FLOOR]

    private static Widget FloorLines(GradedFrame frame, Bound<(UnitsNet.Length Near, UnitsNet.Length Far)> span, Func<UnitsNet.Length, bool, string> label) {
        CameraView camera = frame.Camera;
        LengthUnit unit = camera.Unit;
        double unitsPerMeter = Quantities.As(UnitsNet.Length.FromMeters(1d), unit);
        double minimum = s_distance.Low.At * unitsPerMeter;
        double farthest = span.Value.Map(pair => Quantities.As(pair.Far, unit)).Filter(double.IsFinite).IfNone(minimum);
        double maximum = double.Max(farthest + minimum, frame.DepthRange.Map(pair => Quantities.As(pair.Far, unit)).IfNone(camera.Window.Far));
        Seq<bool> ends = span.Value.Exists(static pair => pair.Near < pair.Far) ? [true, false] : [true];
        return Monoid.combine(ends.Map(first => (Widget)FloorLine(camera, span, label, first, (minimum, maximum))));
    }

    private static Handle FloorLine(CameraView camera, Bound<(UnitsNet.Length Near, UnitsNet.Length Far)> span, Func<UnitsNet.Length, bool, string> label, bool first,
        (double Min, double Max) range) {
        Plane eye = camera.Pose.Frame;
        Rectangle3d sheet = camera.Sheet;
        LengthUnit unit = camera.Unit;
        Bound<UnitsNet.Length> distance = span.Focused(pair => Optional(first ? pair.Near : pair.Far).Filter(static at => double.IsFinite(at.Meters.ToDouble())),
            (pair, value) => first ? (value, pair.Far) : (pair.Near, value)) with {
            Key = new Key.Named(first ? nameof(CoverageSource.Distance.Near) : nameof(CoverageSource.Distance.Far)).Under(span.Key),
            Name = first ? DarkroomWords.Write(LocalText.Culture, "Part.Near") : DarkroomWords.Write(LocalText.Culture, "Part.Far"),
            Domain = new Domain<UnitsNet.Length>.Measured(s_distance.Within(range.Min, range.Max)),
        };
        double at = distance.Value.Map(length => Quantities.As(length, unit)).IfNone(range.Min);
        Vector3d sight = -eye.ZAxis;
        Vector3d along = new(sight.X, sight.Y, 0d);
        Vector3d vertical = sheet.Plane.YAxis;
        bool floor = !along.IsTiny() && double.Abs(vertical.Z) > RhinoMath.ZeroTolerance && camera.TargetDepth > 0d;
        Point3d origin = new(eye.Origin.X, eye.Origin.Y, 0d);
        double depth = Vector3d.Multiply(origin - eye.Origin, sight);
        double scale = floor ? along.Length : 1d;
        double Traveled(double value) => floor ? (value - depth) / scale : value;
        Bound<double> traveled = distance.Focused(length => Some(Traveled(Quantities.As(length, unit))),
            (_, moved) => Quantities.From(floor ? moved * scale + depth : moved, unit)) with {
            Domain = new Domain<double>.Measured(Scale.Free.Within(Traveled(range.Min), Traveled(range.Max))),
        };
        Point3d OnFloor(double edge) {
            Point3d point = sheet.PointAt(edge, 0.5d);
            Point3d section = camera.Pose.Lens is CameraLens.Parallel ? point + sight * (at - camera.TargetDepth)
                : eye.Origin + (point - eye.Origin) * (at / camera.TargetDepth);
            return section - vertical * (section.Z / vertical.Z);
        }

        Point3d left = floor ? OnFloor(0d) : sheet.PointAt(0.22d, 0.2d);
        Point3d right = floor ? OnFloor(1d) : sheet.PointAt(0.78d, 0.2d);
        Handle handle = floor ? Handles.Along(traveled, new Ray3d(origin, along / scale)) : Handles.Along(traveled, new LineCurve(left, right));
        return handle with {
            Grip = handle.Grip with { Readout = Some<Readout>(label(Quantities.From(at, unit), first)) },
            Beside = [
                new WidgetPart(new Primitive.Path(left, right)) {
                    Role = WidgetRole.Line,
                    Style = new WidgetStyle { Width = Some<Scalar>(4d), Cover = 1.5d },
                },
            ],
        };
    }

    // --- [COVERAGE]

    private static CoverageLayer LightLayer(Coverage where)
        => Mask(where).Layers.Find(static layer => Matches(PartBy.Light, layer.Source)).IfNone(static () => new CoverageLayer(CoverageSource.Light.Default));

    private static Property<DarkroomState, double> PartLight(CultureInfo culture, Guid id)
        => EffectValue(id, new Key.Named(nameof(CoverageSource.Light)).Under(new Key.Named(nameof(PictureTool.Part))), DarkroomWords.Write(culture, "Pill.Light"), LightStops,
            static effect => Some(LightLayer(effect.Where).Source is CoverageSource.Light light
                ? StopsAt(float.IsNegativeInfinity(light.Levels.Low) ? light.Levels.High : light.Levels.Low) : 0d),
            static (effect, stops) => {
                CoverageLayer layer = LightLayer(effect.Where);
                CoverageSource.Light light = layer.Source is CoverageSource.Light held ? held : CoverageSource.Light.Default;
                LevelRange levels = float.IsNegativeInfinity(light.Levels.Low)
                    ? new LevelRange(float.NegativeInfinity, LightAt(stops))
                    : new LevelRange(LightAt(stops), float.PositiveInfinity);
                return effect with { Where = SetMaskLayer(effect.Where, layer with { Source = light with { Levels = levels } }) };
            });

    private static CoverageLayer DistanceLayer(Coverage where)
        => Mask(where).Layers.Find(static layer => Matches(PartBy.Distance, layer.Source))
            .IfNone(static () => new CoverageLayer(DistanceEdge(s_maskDistance)));

    private static Property<DarkroomState, (UnitsNet.Length Near, UnitsNet.Length Far)> PartDistance(CultureInfo culture, Guid id)
        => EffectValue(id, new Key.Named(nameof(CoverageSource.Distance)).Under(new Key.Named(nameof(PictureTool.Part))), DarkroomWords.Write(culture, "Pill.Distance"), s_distance,
            static effect => Some(DistanceLayer(effect.Where).Source is CoverageSource.Distance distance
                ? (distance.Near, Far: distance.Near) : (Near: s_maskDistance, Far: s_maskDistance)),
            static (effect, pair) => effect with { Where = SetMaskLayer(effect.Where, DistanceLayer(effect.Where) with { Source = DistanceEdge(pair.Near) }) });

    private static CoverageSource.Distance DistanceEdge(UnitsNet.Length near) => new(near, UnitsNet.Length.FromMeters(float.BitIncrement((float)near.Meters)));

    private static (UnitsNet.Length Near, UnitsNet.Length Far) DistanceEnds(CoverageLayer layer)
        => layer.Source is CoverageSource.Distance held ? (held.Near, held.Far) : (CoverageSource.Distance.Default.Near, CoverageSource.Distance.Default.Far);

    private static Fin<Effect> RoutedDistance(Effect effect, Key setting, (UnitsNet.Length Near, UnitsNet.Length Far) pair, CoverageSource.Distance initial)
        => PutSource(effect, setting, layer => layer with {
            Source = pair.Near.CompareTo(pair.Far) switch {
                < 0 => new CoverageSource.Distance(pair.Near, pair.Far),
                > 0 => new CoverageSource.Distance(pair.Far, pair.Near),
                _ => DistanceEdge(pair.Near),
            },
            Inverted = layer.Inverted != (pair.Near > pair.Far),
        }, initial);

    private static CoverageLayer PickedLayer(Effect effect, Key setting, CoverageSource initial) => PickedLayer(Layers(effect, setting), initial);

    private static CoverageLayer PickedLayer(Seq<CoverageLayer> layers, CoverageSource initial)
        => layers.Find(layer => layer.Source.GetType() == initial.GetType()).IfNone(() => new CoverageLayer(initial));

    private static Fin<Effect> PutSource(Effect effect, Key setting, Func<CoverageLayer, Fin<CoverageLayer>> edit, CoverageSource initial)
        => from slots in BoundSettings(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting))
           let layers = new Coverage(Layers(effect, slots))
           from layer in edit(PickedLayer(layers.Layers, initial))
           from next in Put(effect, slots, SetLayer(layers, layer, candidate => candidate.Source.GetType() == layer.Source.GetType()))
           select next;

    private static Coverage SetMaskLayer(Coverage current, CoverageLayer next)
        => SetLayer(current, next, layer => !IsAmplitude(layer.Response) && layer.Source.GetType() == next.Source.GetType()
            && (layer.Source is not CoverageSource.Light light || light.Channel == EdgeChannel.Luma));

    private static Coverage SetLayer(Coverage current, CoverageLayer next, Func<CoverageLayer, bool> matches)
        => current.Layers.Map((layer, index) => (Layer: layer, Index: index)).Find(row => matches(row.Layer))
            .Map(row => new Coverage(current.Layers.Map((layer, index) => index == row.Index ? next : layer).Strict()))
            .IfNone(() => new Coverage(current.Layers.Add(next)));

    private static Property<DarkroomState, T> EffectValue<T>(Guid id, Key setting, string name, Scale scale,
        Func<Effect, Option<T>> read, Func<Effect, T, Fin<Effect>> write) where T : notnull
        => Property.Of(static (T value) => value).Under<DarkroomState>(
            room => room.Stack.Find(id).Bind(read), (room, value) => room.Edited(id, effect => write(effect, value))) with {
            Name = name,
            Key = setting.Under(DarkroomInterface.KeyOf(id)),
            Domain = _ => new Domain<T>.Measured(scale),
        };

    private static float LightAt(double stops) => Metering.MiddleGray * float.Exp2((float)stops);

    private static double StopsAt(float light) => double.Clamp(double.Log2(light / Metering.MiddleGray), LightStops.Low.At, LightStops.High.At);
}
