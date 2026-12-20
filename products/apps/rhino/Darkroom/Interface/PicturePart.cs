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
using Rasm.Presentation;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rhino;
using Rhino.UI;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PicturePart {
    private static readonly Unicolour s_outline = new(ColourSpace.Rgb, 1d);
    private static readonly Unicolour s_shade = new(ColourSpace.Rgb, 0d);
    internal static Notation.Number Stops { get; } = new(1) { Signed = true, Suffix = DarkroomWords.Write(LocalText.Culture, "Light.Stops") };
    internal static Scale LightStops { get; } = new Scale(Stops).Within(ScopeKind.Stops.Low, ScopeKind.Stops.High) with { Step = 0.1d };
    private static readonly Scale s_distance = Scale.Length.Above(0d);
    private static readonly Key s_value = new Key.Named(nameof(Varying<>.Value));
    private static readonly Key s_least = new Key.Named(nameof(Varying<>.Least));
    private static readonly Key s_follows = new Key.Named(nameof(Varying<>.Follows));

    private static readonly Command<DarkroomState> s_done = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Pill.Done"), static room =>
        DarkroomState.Write(room.Document, static view => view with { Tool = None, Preview = None }));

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
            .Find(mode => effect.Where.Layers.Exists(layer => Matches(mode, layer.Source)))
            .IfNone(() => toSeq(PartBy.Items).Find(mode => Available(room, mode)).IfNone(PartBy.Light))));

    internal static Fin<IO<Unit>> OpenVariation(DarkroomState room, Effect effect, Key setting)
        => BoundSettings(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting)).Bind(slots =>
            (Layers(effect, slots).IsEmpty && !HasMotion(effect, slots.Value.Key) && Mode(effect, slots) != VaryBy.Unlike
                ? Switched(effect, setting, VaryBy.Place, None)
                : effect).Map(next => when(next != effect, room.Apply(new EffectEdit.Replace(next))).As()
                    >> DarkroomState.Write(room.Document, view => view with { Tool = Some<PictureTool>(new PictureTool.Vary(effect.Id, setting)), Preview = None })));

    public static Coverage Toggled(Coverage current, PartBy mode, FrameSample sample)
        => Id(mode, sample).Fold(current, (held, id) => held.Edited(layer => Matches(mode, layer.Source), prior => prior.Match(
            Some: layer => {
                Seq<Guid> ids = OwnerIds(layer.Source);
                Seq<Guid> changed = ids.Exists(owner => owner == id) ? ids.Filter(owner => owner != id).Strict() : ids.Add(id);
                return Some(changed).Filter(static owners => !owners.IsEmpty).Map(owners => layer with { Source = OwnerSource(mode, owners) });
            },
            None: () => Some(new CoverageLayer(OwnerSource(mode, [id]))))));

    private static Option<Guid> Id(PartBy mode, FrameSample sample)
        => mode.Map(material: sample.Material, @object: sample.Object, light: None, distance: None, hue: None, gradient: None);

    private static bool Matches(PartBy mode, CoverageSource source)
        => mode.Map(material: source is CoverageSource.Materials, @object: source is CoverageSource.Objects,
            light: source is CoverageSource.Light light && light.Channel == EdgeChannel.Luma,
            distance: source is CoverageSource.Distance, hue: source is CoverageSource.Color, gradient: source is CoverageSource.Ramp);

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

    private static Option<(UnitPoint Point, FrameSample Sample)> At(WidgetState<DarkroomState> room)
        => from session in room.Session
           from spot in session.Spot
           from point in room.Value.Picture.Projected(spot)
           from sample in room.Value.Picture.Sample(point)
           select (point, sample);

    private static (Widget Handles, Option<PictureKind> Picture) Part(WidgetState<DarkroomState> room, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        QuantityFormat quantities = RhinoQuantities.Of(room.Document);
        (Widget, Option<PictureKind>) Isolated(Widget handles, bool dim = true)
            => (handles, Preview(room.Value, frame, effect.Id, effect.Where, dim));
        return Available(room.Value, tool.By) ? tool.By.Switch<(Widget, Option<PictureKind>)>(
            material: () => Picking(room, frame, tool.By, effect),
            @object: () => Picking(room, frame, tool.By, effect),
            light: () => Isolated(LightBar(frame.Camera.Sheet, Seq(true, false)
                .Map(first => room.Of(PartLight(quantities.Culture, effect.Id, first))).Filter(static bound => bound.Value.IsSome))),
            distance: () => (from range in frame.DepthRange
                             let start = (range.Near + range.Far) / 2d
                             let layer = DistanceLayer(effect.Where, start)
                             select Isolated(FloorLines(frame, room.Of(PartDistance(quantities.Culture, effect.Id, start)),
                                 (at, _) => PartDistanceText(quantities, layer, at)), dim: false)).IfNone(() => Isolated(Widget.Empty)),
            hue: () => Coloring(room, frame, effect),
            gradient: () => Isolated(PartGradient(room, frame.Camera.Sheet, effect)))
            : Isolated(Widget.Empty);
    }

    private static (Widget Handles, Option<PictureKind> Picture) Coloring(WidgetState<DarkroomState> room, GradedFrame frame, Effect effect) {
        Rectangle3d sheet = frame.Camera.Sheet;
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        string action = DarkroomWords.Write(culture, "Part.SampleHue");
        Widget press = DarkroomModel.PickSurface(room, frame, PartKey(effect.Id, PartBy.Hue), action, (state, point) => DarkroomModel.SceneHue(frame, point)
            .Map(rgb => state.Edited(effect.Id, live => live with { Where = WithHue(live.Where, rgb).IfNone(live.Where) })).IfNone(state));
        return (from session in room.Session
                from point in session.Spot.Bind(room.Value.Picture.Projected)
                let mask = DarkroomModel.SceneHue(frame, point).Bind(rgb => WithHue(effect.Where, rgb))
                select (press + PickCaption(mask.IsSome ? action : DarkroomWords.Write(culture, "Part.NoHue"), "", sheet.PointAt(point)),
                    Preview(room.Value, frame, effect.Id, mask.IfNone(effect.Where))))
            .IfNone((press, Preview(room.Value, frame, effect.Id, effect.Where)));
    }

    private static Option<Coverage> WithHue(Coverage coverage, System.Numerics.Vector3 rgb)
        => coverage.Layers.Find(static layer => layer.Source is CoverageSource.Color)
            .Bind(static layer => layer.Source is CoverageSource.Color color ? Some(color.Range) : None).Match(
                Some: range => range.Around(rgb).Map(static next => new CoverageSource.Color(next)),
                None: () => CoverageSource.Color.Hue(rgb, width: 1f / 8f, feather: 1f / 24f)).ToOption()
            .Map(color => coverage.Edited(static layer => layer.Source is CoverageSource.Color, prior =>
                Some(prior.IfNone(() => new CoverageLayer(color)) with { Source = color with { FromSource = true } })));

    private static Option<PictureKind> Preview(DarkroomState room, GradedFrame frame, Guid effect, Coverage coverage, bool dim = true)
        => Some<PictureKind>(coverage switch {
            { Layers.IsEmpty: true } => new PictureKind.Graded(room.EffectiveStack),
            var supported when supported.Needs.Guides.ForAll(guide => frame.Channels.Exists(channel => channel == guide.Channel))
                => new PictureKind.Isolated(room.EffectiveStack, supported, DimOutside: dim, s_outline) { Effect = Some(effect) },
            _ => new PictureKind.Graded(room.EffectiveStack),
        });

    private static (Widget Handles, Option<PictureKind> Picture) Picking(WidgetState<DarkroomState> room, GradedFrame frame, PartBy mode, Effect effect) {
        Coverage mask = effect.Where;
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        string edit = DarkroomWords.Write(culture, "Part.Title", ("effect", effect.Kind.Name));
        Widget press = DarkroomModel.PickSurface(room, frame, PartKey(effect.Id, mode), edit, (state, point) => frame.At(point)
            .Filter(sample => Id(mode, sample).IsSome)
            .Map(sample => state.Edited(effect.Id, live => live with { Where = Toggled(live.Where, mode, sample) })).IfNone(state));
        return At(room).Match<(Widget, Option<PictureKind>)>(
            Some: hit => {
                DarkroomState current = room.Value;
                Point3d at = frame.Camera.Sheet.PointAt(hit.Point);
                Option<Guid> owner = Id(mode, hit.Sample);
                bool shared = mode == PartBy.Material ? hit.Sample.SharedMaterialId : hit.Sample.SharedObjectId;
                return owner.Match<(Widget, Option<PictureKind>)>(
                    Some: id => {
                        Coverage after = Toggled(mask, mode, hit.Sample);
                        Option<CoverageLayer> picking = mask.Layers.Find(layer => Matches(mode, layer.Source));
                        bool selected = picking.Exists(layer => OwnerIds(layer.Source).Exists(ownerId => ownerId == id));
                        bool inverted = picking.Exists(static layer => layer.Inverted);
                        string action = DarkroomWords.Write(culture, (selected, inverted) switch {
                            (false, false) => "Part.AddOwner",
                            (true, false) => "Part.RemoveOwner",
                            (false, true) => "Part.ExcludeOwner",
                            (true, true) => "Part.IncludeOwner",
                        }, ("name", current.OwnerName(id)));
                        Option<Guid> context = mode == PartBy.Material ? hit.Sample.Object : hit.Sample.Material;
                        string detail = string.Join(culture.TextInfo.ListSeparator + " ",
                            context.Map(current.OwnerName).ToSeq() + hit.Sample.Distance.Map(depth => Distance(current, depth)).ToSeq());
                        return (press + PickCaption(action, detail, at), Preview(current, frame, effect.Id, after));
                    },
                    None: () => (press + (shared ? PickCaption(DarkroomWords.Write(culture, "Part.SharedId"), "", at) : Widget.Empty),
                        Preview(current, frame, effect.Id, mask)));
            },
            None: () => (press, Preview(room.Value, frame, effect.Id, mask)));
    }

    private static Key PartKey(Guid effect, PartBy mode) => new Key.Named(mode.ToString())
        .Under(new Key.Named(nameof(PictureTool.Part))).Under(DarkroomInterface.KeyOf(effect));

    internal static Widget PickCaption(string action, string detail, Point3d at) {
        Readout heading = ((Readout)action).Weighted(Rhino.DocObjects.Font.FontWeight.Semibold);
        Readout plate = detail.Length is 0 ? heading : heading + (Readout)$"\n{detail}";
        return new WidgetPart(new Primitive.Grip(at) { Marker = GripUserInterfaceObjectShape.Circle }) { Role = WidgetRole.Handle }
            + new WidgetPart(new Primitive.Label(plate, at) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label };
    }

    // --- [WORDS]

    public static Seq<Row<DarkroomState>> Words(DarkroomState room)
        => room.View.Tool.Bind(tool => tool switch {
            PictureTool.Part part => room.Stack.Find(part.Effect).Map(effect => PartWords(room, part, effect)),
            PictureTool.Vary vary => room.Stack.Find(vary.Effect).Map(effect => VaryWords(room, vary, effect)),
            PictureTool.Light or PictureTool.Strip or PictureTool.Stops or PictureTool.Compare or PictureTool.Frame
            or PictureTool.HuePick or PictureTool.Changes or PictureTool.Layers => None,
        }).IfNone([]);

    private static Seq<Row<DarkroomState>> PartWords(DarkroomState room, PictureTool.Part tool, Effect effect) {
        Coverage mask = effect.Where;
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        CoverageLayer light = LightLayer(effect.Where);
        Seq<Row<DarkroomState>> modes = toSeq(PartBy.Items).Filter(mode => Available(room, mode))
            .Map(Row<DarkroomState> (mode) => Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture,
                mode.Map(material: "Part.Material", @object: "Part.Object", light: "Pill.Light",
                    distance: "Pill.Distance", hue: "Part.Hue", gradient: "Part.Gradient")), state => DarkroomState.Write(state.Document, view =>
                        view.Held<PictureTool.Part>().Exists(active => active.Effect == tool.Effect)
                            ? view with { Preview = None, Tool = Some<PictureTool>(tool with { By = mode }) } : view)) with {
                Emphasis = mode == tool.By ? Emphasis.Primary : Emphasis.Standard,
            });
        Option<UnitsNet.Length> start = room.Picture.Frame.Bind(static frame => frame.DepthRange).Map(static range => (range.Near + range.Far) / 2d);
        Option<CoverageLayer> Present(Coverage coverage) => coverage.Layers.Find(layer => Matches(tool.By, layer.Source));
        Option<CoverageLayer> Selected(Coverage coverage)
            => Present(coverage) || (tool.By == PartBy.Light ? Some(LightLayer(coverage))
                : tool.By == PartBy.Distance ? start.Map(at => DistanceLayer(coverage, at))
                : tool.By == PartBy.Gradient ? Some(GradientLayer(coverage)) : None);
        Seq<Row<DarkroomState>> inversion = Selected(effect.Where).Filter(_ => Available(room, tool.By)).Map<Row<DarkroomState>>(picked =>
            Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Part.Invert"), state => state.Edited(effect.Id, current =>
                Selected(current.Where).Fold(current, static (held, layer) =>
                    held with { Where = SetMaskLayer(held.Where, layer with { Inverted = !layer.Inverted }) }))) with {
                Emphasis = picked.Inverted ? Emphasis.Primary : Emphasis.Standard,
            }).ToSeq();
        Seq<Row<DarkroomState>> bands = Some(light.Source).Filter(_ => tool.By == PartBy.Light && Available(room, tool.By))
            .Bind(static source => source is CoverageSource.Light value ? Some(value) : None).Map<Row<DarkroomState>>(value =>
                Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Part.LightBand"), state => state.Edited(effect.Id, current => {
                    CoverageLayer held = LightLayer(current.Where);
                    return current with {
                        Where = SetMaskLayer(current.Where, held.Source is CoverageSource.Light lightKey
                        ? held with { Source = lightKey with { Levels = Band(lightKey.Levels) } } : held)
                    };
                })) with { Emphasis = IsBand(value.Levels) ? Emphasis.Primary : Emphasis.Standard }).ToSeq();
        return [
            Words(nameof(PictureTool.Part), tool.By == PartBy.Distance && mask.Layers.Exists(static layer => layer.Source is CoverageSource.Distance)
                    ? effect.Kind.Name : DarkroomWords.Write(culture, "Part.Title", ("effect", effect.Kind.Name)),
                Some(mask.Layers switch {
                    [] => DarkroomWords.Write(culture, tool.By == PartBy.Hue ? "Part.SampleHue" : "Part.Prompt"),
                    [{ Inverted: false, Source: CoverageSource.Materials { Ids.Count: > 2 and var count } }]
                        => DarkroomWords.Write(culture, "Part.Materials", ("count", count)),
                    [{ Inverted: false, Source: CoverageSource.Objects { Ids.Count: > 2 and var count } }]
                        => DarkroomWords.Write(culture, "Part.Objects", ("count", count)),
                    _ => Title(room, mask),
                })),
            .. modes,
            .. bands,
            .. inversion,
            .. Present(mask).Filter(selected => mask.Layers.Head.ForAll(first => first != selected)).Map<Row<DarkroomState>>(_ =>
                Row.Choose<DarkroomState, MaskOperation>(DarkroomWords.Write(culture, "Part.Combine"), static _ => toSeq(MaskOperation.Items),
                    (state, operation) => state.Edited(effect.Id, current => Present(current.Where).Fold(current, (held, layer) => held with {
                        Where = SetMaskLayer(held.Where, layer with { Operation = operation }),
                    }))) with {
                    Face = (_, operation) => new Item<MaskOperation>(operation.Map(add: DarkroomWords.Write(culture, "Part.Union"),
                        subtract: DarkroomWords.Write(culture, "Part.Subtract"), multiply: DarkroomWords.Write(culture, "Part.Intersect"))),
                }).ToSeq(),
            .. Present(mask).Map<Row<DarkroomState>>(_ => Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Part.ClearSource"),
                state => state.Edited(effect.Id, current => current with {
                    Where = current.Where.Edited(layer => Matches(tool.By, layer.Source), static _ => None),
                }))).ToSeq(),
            Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Part.Whole"), state => Leaving(state,
                effect.Id, static current => current with { Where = Coverage.Whole })),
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
        => room.Picture.Frame.Exists(frame => mode.Map(
            material: frame.CanIdentify(GuideRole.MaterialId),
            @object: frame.CanIdentify(GuideRole.ObjectId),
            light: true, distance: frame.DepthRange.IsSome, hue: true, gradient: true));

    private static bool IsBand(LevelRange range) => float.IsFinite(range.Low) && float.IsFinite(range.High);

    private static LevelRange Band(LevelRange range)
        => (float.IsFinite(range.Low), float.IsFinite(range.High)) switch {
            (true, true) => new LevelRange(range.Low, float.PositiveInfinity),
            (false, true) => new LevelRange(LightAt(double.Max(LightStops.Low.At, StopsAt(range.High) - 2d)), range.High),
            (true, false) => new LevelRange(range.Low, LightAt(double.Min(LightStops.High.At, StopsAt(range.Low) + 2d))),
            (false, false) => new LevelRange(LightAt(-2d), LightAt(2d)),
        };

    internal static string Title(DarkroomState room, Coverage coverage, bool brief = false)
        => coverage switch {
            { Layers: [CoverageLayer { Source: CoverageSource.Distance distance } edge] }
                when IsDistanceEdge(distance.Near, distance.Far)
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
           from value in Number(slots.Value, effect).ToFin(Fault.Of(PresentationReason.Unfit, setting))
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
                place: unkeyed => Covered(unkeyed, slots, prior, s_ramp),
                distance: unkeyed => Covered(unkeyed, slots, prior, depth.Filter(at => at > UnitsNet.Length.FromMeters(2d))
                    .Map(at => new CoverageSource.Distance(at / 2d, at * 1.5d)).IfNone(CoverageSource.Distance.Default)),
                light: unkeyed => Covered(unkeyed, slots, prior, CoverageSource.Light.Default with {
                    Levels = new LevelRange(LightAt(-2d), LightAt(2d)),
                    LuminanceRamp = true,
                }),
                patches: unkeyed => Covered(unkeyed, slots, prior, CoverageSource.Clouds.Default),
                frames: unkeyed => duration.ToFin(Fault.Of(PresentationReason.Unfit, DarkroomWords.Write(LocalText.Culture, "Refusal.Vary.Single"))).Bind(end => Cleared(unkeyed, slots)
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

    private static Seq<CoverageLayer> Layers(Effect effect, Key setting) => BoundSettings(effect, setting).Map(slots => Layers(effect, slots)).IfNone([]);

    private static Seq<CoverageLayer> Layers(Effect effect, Variation slots)
        => slots.Follows.Match(
            Some: follows => follows.Read(effect).Flatten().Map(static value => value.Layers).IfNone([]),
            None: () => effect.Modulation.Layers);

    private static Fin<Effect> Put(Effect effect, Variation slots, Coverage next)
        => slots.Follows.Match(
            Some: follows => follows.Written(effect, next.Layers.IsEmpty ? None : Some(next)),
            None: () => next.Layers.Traverse(static layer => layer.Inverted
                ? ToneCurve.Validated(layer.Response.Knots.Rev().Map(static knot => knot with { X = knot.X.Complement }))
                    .Map(curve => layer with { Response = curve, Inverted = false })
                : layer).As().Map(layers => effect with { Modulation = new Coverage(layers) }));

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
            => Property is Property<TCase, TValue> value ? Lifted<T, TCase, TValue>(value) : Fault.Of(PresentationReason.Derived, Property.Key).Throw<Property<Effect>>();
    }

    private static Property<Effect, TValue> Lifted<T, TCase, TValue>(Property<TCase, TValue> property)
        where T : class, IEffect<T> where TCase : notnull where TValue : notnull
        => property.Under<Effect>(
            static effect => effect is Effect<T> { State: TCase state } ? Some(state) : None,
            static (effect, state) => effect is Effect<T> typed && state is T next
                ? typed with { State = next }
                : Fault.Of(PresentationReason.Unfit, effect.Kind));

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

    private static readonly CoverageSource.Ramp s_ramp = new(new UnitLine(Inside(UnitPoint.Top), Inside(UnitPoint.Bottom)));

    private static UnitPoint Inside(UnitPoint at) => UnitPoint.Clamped(System.Numerics.Vector2.Lerp(UnitPoint.Center.Vector, at.Vector, (float)Fraction.Half));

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
        bool firstStrong = BoundSettings(effect, setting).Bind(slots => EndValues(effect, slots)).Exists(ends => double.Abs(ends.First) > double.Abs(ends.Second));
        return RampAxis(sheet, line, place, firstStrong) + ViewEnds(room, sheet, effect.Id, setting, place);
    }

    private static CoverageLayer GradientLayer(Coverage where)
        => where.Layers.Find(static layer => layer.Source is CoverageSource.Ramp).IfNone(static () => new CoverageLayer(s_ramp));

    private static Widget PartGradient(WidgetState<DarkroomState> room, Rectangle3d sheet, Effect effect) {
        CultureInfo culture = LocalText.Culture;
        CoverageLayer layer = GradientLayer(effect.Where);
        Bound<UnitLine> line = room.Of(EffectValue(effect.Id, new Key.Named(nameof(CoverageSource.Ramp)).Under(new Key.Named(nameof(PictureTool.Part))),
            DarkroomWords.Write(culture, "Part.Gradient"), Scale.Free,
            current => GradientLayer(current.Where).Source is CoverageSource.Ramp ramp ? Some(ramp.Along) : None,
            (current, along) => current with {
                Where = SetMaskLayer(current.Where, GradientLayer(current.Where) with { Source = new CoverageSource.Ramp(along) }),
            }));
        UnitLine place = line.Value.IfNone(s_ramp.Along);
        Fraction Kept(Fraction value) {
            Fraction response = layer.Response.At(value);
            return layer.Inverted ? Fraction.Clamped(1f - (float)response) : response;
        }

        Fraction first = Kept(Fraction.MinValue);
        Fraction last = Kept(Fraction.MaxValue);
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        Widget Label(UnitPoint at, Fraction value) => new WidgetPart(new Primitive.Label(
            format.Write(Scale.Percent.Notation, (float)value), sheet.PointAt(at)) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label };
        return RampAxis(sheet, line, place, (float)first > (float)last) + Label(place.From, first) + Label(place.To, last);
    }

    private static Widget RampAxis(Rectangle3d sheet, Bound<UnitLine> line, UnitLine place, bool firstStrong) {
        Point3d first = sheet.PointAt(place.From);
        Point3d last = sheet.PointAt(place.To);
        Seq<Fraction> divisions = Fraction.Partition(9);
        Rail rail = new(new Primitive.Path(first, last), 0d, 1d);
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
        return axis + RampGrip(sheet, Handle(from: true), firstStrong) + RampGrip(sheet, Handle(from: false), !firstStrong);
    }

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
            Point3d at = sheet.PointAt(point);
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
                               from prior in EndValues(effect, slots).ToFin(Fault.Of(PresentationReason.Unfit, setting))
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
        return from changed in slots.Value.Changed(effect, _ => high).ToFin(Fault.Of(PresentationReason.Unfit, slots.Value.Key)).Bind(identity)
               let layers = Layers(changed, slots)
               let invert = layers.Head.Exists(layer => Reversed(layer, slots) != reversed)
               from varied in slots.Least.Match(
                   Some: least => least.Written(changed, share).Bind(next => Put(next, slots,
                       new Coverage(layers.Map(layer => layer with { Inverted = layer.Inverted != invert })))),
                   None: () => Fault.Unless(share >= 0f, PresentationReason.Range, share)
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
        float moved = LightAt(stops);
        (float, float) ends = (index, light.LuminanceRamp) switch {
            (0, true) => (float.Min(moved, light.Levels.High * float.Exp2(-(float)LightStops.Step)), light.Levels.High),
            (_, true) => (light.Levels.Low, float.Max(moved, light.Levels.Low * float.Exp2((float)LightStops.Step))),
            (0, false) => (moved, light.Levels.High),
            (_, false) => (light.Levels.Low, moved),
        };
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
        const double Minimum = 0d;
        double farthest = span.Value.Map(pair => Quantities.As(pair.Far, unit)).Filter(double.IsFinite).IfNone(Minimum);
        double maximum = double.Max(farthest + unitsPerMeter, frame.DepthRange.Map(pair => Quantities.As(pair.Far, unit)).IfNone(camera.Window.Far));
        Seq<bool> ends = span.Value.Exists(static pair => pair.Near != pair.Far) ? [true, false] : [true];
        return Monoid.combine(ends.Map(first => (Widget)FloorLine(camera, span, label, first, (Minimum, maximum))));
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
        => where.Layers.Find(static layer => Matches(PartBy.Light, layer.Source)).IfNone(static () => new CoverageLayer(CoverageSource.Light.Default));

    private static Property<DarkroomState, double> PartLight(CultureInfo culture, Guid id, bool first)
        => EffectValue(id, new Key.Ordinal(first ? 0u : 1u)
                .Under(new Key.Named(nameof(CoverageSource.Light))).Under(new Key.Named(nameof(PictureTool.Part))),
            DarkroomWords.Write(culture, "Pill.Light"), LightStops,
            effect => LightLayer(effect.Where).Source is CoverageSource.Light light
                ? Optional(first ? light.Levels.Low : light.Levels.High).Filter(float.IsFinite).Map(StopsAt) : None,
            (effect, stops) => {
                CoverageLayer layer = LightLayer(effect.Where);
                CoverageSource.Light light = layer.Source is CoverageSource.Light held ? held : CoverageSource.Light.Default;
                return effect with { Where = SetMaskLayer(effect.Where, LightEnded(layer, light, first ? 0 : 1, stops)) };
            });

    private static CoverageLayer DistanceLayer(Coverage where, UnitsNet.Length start)
        => where.Layers.Find(static layer => Matches(PartBy.Distance, layer.Source))
            .IfNone(() => new CoverageLayer(DistanceEdge(start)));

    private static Property<DarkroomState, (UnitsNet.Length Near, UnitsNet.Length Far)> PartDistance(CultureInfo culture, Guid id, UnitsNet.Length start)
        => EffectValue<(UnitsNet.Length Near, UnitsNet.Length Far)>(id, new Key.Named(nameof(CoverageSource.Distance)).Under(new Key.Named(nameof(PictureTool.Part))),
            DarkroomWords.Write(culture, "Pill.Distance"), s_distance,
            effect => {
                (UnitsNet.Length near, UnitsNet.Length far) = DistanceEnds(DistanceLayer(effect.Where, start));
                return Some((Near: near, Far: IsDistanceEdge(near, far) ? near : far));
            },
            (effect, pair) => {
                CoverageLayer layer = DistanceLayer(effect.Where, start);
                (UnitsNet.Length near, UnitsNet.Length far) = DistanceEnds(layer);
                bool edge = IsDistanceEdge(near, far);
                return effect with { Where = SetMaskLayer(effect.Where, edge ? layer with { Source = DistanceEdge(pair.Near) } : DistanceEnded(layer, pair)) };
            });

    private static bool IsDistanceEdge(UnitsNet.Length near, UnitsNet.Length far) => (float)far.Meters <= float.BitIncrement((float)near.Meters);

    private static CoverageSource.Distance DistanceEdge(UnitsNet.Length near) => new(near, UnitsNet.Length.FromMeters(float.BitIncrement((float)near.Meters)));

    private static (UnitsNet.Length Near, UnitsNet.Length Far) DistanceEnds(CoverageLayer layer)
        => layer.Source is CoverageSource.Distance held ? (held.Near, held.Far) : (CoverageSource.Distance.Default.Near, CoverageSource.Distance.Default.Far);

    private static CoverageLayer DistanceEnded(CoverageLayer layer, (UnitsNet.Length Near, UnitsNet.Length Far) pair)
        => layer with {
            Source = pair.Near.CompareTo(pair.Far) switch {
                < 0 => new CoverageSource.Distance(pair.Near, pair.Far),
                > 0 => new CoverageSource.Distance(pair.Far, pair.Near),
                _ => DistanceEdge(pair.Near),
            },
            Inverted = layer.Inverted != (pair.Near > pair.Far),
        };

    private static Fin<Effect> RoutedDistance(Effect effect, Key setting, (UnitsNet.Length Near, UnitsNet.Length Far) pair, CoverageSource.Distance initial)
        => PutSource(effect, setting, layer => DistanceEnded(layer, pair), initial);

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
        => SetLayer(current, next, layer => layer.Source.GetType() == next.Source.GetType()
            && (layer.Source is not CoverageSource.Light light || light.Channel == EdgeChannel.Luma));

    private static Coverage SetLayer(Coverage current, CoverageLayer next, Func<CoverageLayer, bool> matches)
        => current.Edited(matches, _ => Some(next));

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
