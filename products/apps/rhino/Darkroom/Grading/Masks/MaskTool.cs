using System.Globalization;
using Darkroom.Pictures;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rhino.UI;

namespace Darkroom.Grading.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaskTool {
    internal static DarkroomView Open(DarkroomState room, Effect effect)
        => DarkroomPanes.OpenTool(room, new PictureTool.Part(effect.Id, toSeq(PartBy.Items)
            .Filter(mode => Available(room, mode))
            .Find(mode => effect.Where.Layers.Exists(layer => mode.Matches(layer.Source)))
            .IfNone(() => toSeq(PartBy.Items).Find(mode => Available(room, mode)).IfNone(PartBy.Light))));

    internal static bool Available(DarkroomState room, PartBy mode) => room.Picture.Frame.Exists(mode.Available);

    // --- [COVERAGE]

    private static Seq<(CoverageLayer Layer, int Index)> Matches(Coverage coverage, PartBy mode)
        => coverage.Layers.Map((layer, index) => (Layer: layer, Index: index)).Filter(held => mode.Matches(held.Layer.Source));

    private static Option<(CoverageLayer Layer, int Index)> Occurrence(Coverage coverage, PictureTool.Part tool)
        => Matches(coverage, tool.By).At(tool.Occurrence);

    private static Coverage Edited(Coverage coverage, PictureTool.Part tool, Func<Option<CoverageLayer>, Option<CoverageLayer>> change)
        => Occurrence(coverage, tool).Match(
            Some: held => new Coverage(coverage.Layers.Map((layer, index) => index == held.Index ? change(Some(layer)) : Some(layer)).Somes().Strict()),
            None: () => new Coverage(coverage.Layers + change(None).ToSeq()));

    private static Seq<Guid> OwnerIds(CoverageSource source)
        => source switch {
            CoverageSource.Materials materials => materials.Ids,
            CoverageSource.Objects objects => objects.Ids,
            CoverageSource.Ramp or CoverageSource.Shape or CoverageSource.Clouds or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Light
                or CoverageSource.Color or CoverageSource.Peaks or CoverageSource.Sky or CoverageSource.Distance or CoverageSource.Elevation or CoverageSource.Facing
                or CoverageSource.Subject => [],
        };

    private static CoverageLayer LightLayer(Coverage where, PictureTool.Part tool)
        => Occurrence(where, tool).Map(static held => held.Layer).IfNone(static () => new CoverageLayer(CoverageSource.Light.Default));

    private static CoverageLayer DistanceLayer(Coverage where, PictureTool.Part tool, UnitsNet.Length start)
        => Occurrence(where, tool).Map(static held => held.Layer)
            .IfNone(() => new CoverageLayer(CoverageControls.DistanceEdge(start)));

    private static CoverageLayer GradientLayer(Coverage where, PictureTool.Part tool)
        => Occurrence(where, tool).Map(static held => held.Layer).IfNone(static () => new CoverageLayer(CoverageControls.DefaultRamp));

    // --- [HANDLES]

    internal static (Widget Handles, Option<PictureKind> Picture) Drawn(WidgetState<DarkroomState> room, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        QuantityFormat quantities = RhinoQuantities.Of(room.Document);
        (Widget, Option<PictureKind>) Isolated(Widget handles)
            => (handles, Preview(room.Value, frame, effect.Id, effect.Where));
        (Widget, Option<PictureKind>) Distance(Widget handles)
            => (handles, Preview(room.Value, frame, effect.Id, effect.Where, dim: false));
        Seq<bool> endpoints = [true, false];
        return Available(room.Value, tool.By) ? tool.By.Switch(
            (Room: room, Frame: frame, Tool: tool, Effect: effect, Quantities: quantities, Endpoints: endpoints,
                Show: (Func<Widget, (Widget, Option<PictureKind>)>)Isolated, Depth: (Func<Widget, (Widget, Option<PictureKind>)>)Distance),
            material: static state => Picking(state.Room, state.Frame, state.Tool, state.Effect),
            @object: static state => Picking(state.Room, state.Frame, state.Tool, state.Effect),
            light: static state => state.Show(CoverageControls.LightBar(state.Frame.Camera.Sheet, state.Endpoints
                .Map(first => state.Room.Of(PartLight(state.Quantities.Culture, state.Tool, first)))
                .Filter(static bound => bound.Value.IsSome))),
            distance: static state => (from range in state.Frame.DepthRange
                                       let start = (range.Near + range.Far) / 2d
                                       let layer = DistanceLayer(state.Effect.Where, state.Tool, start)
                                       select state.Depth(CoverageControls.FloorLines(state.Frame, state.Room.Of(PartDistance(state.Quantities.Culture, state.Tool, start)),
                                           (at, _) => PartDistanceText(state.Quantities, layer, at)))).IfNone(() => state.Show(Widget.Empty)),
            hue: static state => Coloring(state.Room, state.Frame, state.Tool, state.Effect),
            gradient: static state => state.Show(PartGradient(state.Room, state.Frame.Camera.Sheet, state.Tool, state.Effect)))
            : Isolated(Widget.Empty);
    }

    private static (Widget Handles, Option<PictureKind> Picture) Picking(WidgetState<DarkroomState> room, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        PartBy mode = tool.By;
        DarkroomState state = room.Value;
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        string edit = DarkroomWords.Write(culture, "Part.Title", ("effect", effect.Kind.Name));
        return Sampled(room, frame, effect, tool, edit,
            (current, sample) => Id(mode, sample).Map(_ => Toggled(current, tool, sample)),
            (sample, _) => sample.Bind(reading => Id(mode, reading).Match(
                Some: id => Some(Caption(id, reading)),
                None: () => (mode == PartBy.Material ? reading.SharedMaterialId : reading.SharedObjectId)
                    ? Some((DarkroomWords.Write(culture, "Part.SharedId"), "")) : None)));

        (string Action, string Detail) Caption(Guid id, FrameSample sample) {
            Option<CoverageLayer> layer = Occurrence(effect.Where, tool).Map(static held => held.Layer);
            bool selected = layer.Exists(held => OwnerIds(held.Source).Exists(owner => owner == id));
            bool inverted = layer.Exists(static held => held.Inverted);
            string action = DarkroomWords.Write(culture, (selected, inverted) switch {
                (false, false) => "Part.AddOwner",
                (true, false) => "Part.RemoveOwner",
                (false, true) => "Part.ExcludeOwner",
                (true, true) => "Part.IncludeOwner",
            }, ("name", state.OwnerName(id)));
            Option<Guid> other = mode == PartBy.Material ? sample.Object : sample.Material;
            return (action, string.Join(culture.TextInfo.ListSeparator + " ",
                other.Map(state.OwnerName).ToSeq() + sample.Distance.Map(length => Distance(state, length)).ToSeq()));
        }
    }

    private static Option<Guid> Id(PartBy mode, FrameSample sample)
        => mode.Map(material: sample.Material, @object: sample.Object, light: None, distance: None, hue: None, gradient: None);

    private static Coverage Toggled(Coverage current, PictureTool.Part tool, FrameSample sample)
        => Id(tool.By, sample).Fold(current, (held, id) => Edited(held, tool, prior => prior.Match(
            Some: layer => {
                Seq<Guid> ids = OwnerIds(layer.Source);
                Seq<Guid> changed = ids.Exists(owner => owner == id) ? ids.Filter(owner => owner != id).Strict() : ids.Add(id);
                return Some(changed).Filter(static owners => !owners.IsEmpty).Map(owners => layer with { Source = OwnerSource(tool.By, owners) });
            },
            None: () => Some(new CoverageLayer(OwnerSource(tool.By, [id]))))));

    private static CoverageSource OwnerSource(PartBy mode, Seq<Guid> ids)
        => mode == PartBy.Material ? new CoverageSource.Materials(ids) : new CoverageSource.Objects(ids);

    private static Property<DarkroomState, double> PartLight(CultureInfo culture, PictureTool.Part tool, bool first)
        => DarkroomState.Control(tool.Effect, new Key.Ordinal(first ? 0u : 1u).Under(PartKey(tool)),
            DarkroomWords.Write(culture, "Pill.Light"), CoverageControls.LightStops,
            effect => LightLayer(effect.Where, tool).Source is CoverageSource.Light light
                ? Optional(first ? light.Levels.Low : light.Levels.High).Filter(float.IsFinite).Map(CoverageControls.StopsAt) : None,
            (effect, stops) => {
                CoverageLayer layer = LightLayer(effect.Where, tool);
                CoverageSource.Light light = layer.Source is CoverageSource.Light held ? held : CoverageSource.Light.Default;
                return effect with { Where = Edited(effect.Where, tool, _ => Some(CoverageControls.LightEnded(layer, light, first ? 0 : 1, stops))) };
            });

    private static Property<DarkroomState, (UnitsNet.Length Near, UnitsNet.Length Far)> PartDistance(CultureInfo culture, PictureTool.Part tool, UnitsNet.Length start)
        => DarkroomState.Control(tool.Effect, PartKey(tool),
            DarkroomWords.Write(culture, "Pill.Distance"), CoverageControls.DistanceScale,
            effect => {
                (UnitsNet.Length near, UnitsNet.Length far) = CoverageControls.DistanceEnds(DistanceLayer(effect.Where, tool, start));
                return Some((Near: near, Far: CoverageControls.IsDistanceEdge(near, far) ? near : far));
            },
            (effect, pair) => {
                CoverageLayer layer = DistanceLayer(effect.Where, tool, start);
                (UnitsNet.Length near, UnitsNet.Length far) = CoverageControls.DistanceEnds(layer);
                bool edge = CoverageControls.IsDistanceEdge(near, far);
                return effect with { Where = Edited(effect.Where, tool, _ => Some(edge ? layer with { Source = CoverageControls.DistanceEdge(pair.Near) } : CoverageControls.DistanceEnded(layer, pair))) };
            });

    private static (Widget Handles, Option<PictureKind> Picture) Coloring(WidgetState<DarkroomState> room, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        string action = DarkroomWords.Write(culture, "Part.SampleHue");
        return Sampled(room, frame, effect, tool, action,
            (current, sample) => sample.SceneRgb.Filter(HueRange.HasHue).Bind(rgb => WithHue(current, tool, rgb)),
            (_, changed) => Some((changed ? action : DarkroomWords.Write(culture, "Part.NoHue"), "")));
    }

    private static Option<Coverage> WithHue(Coverage coverage, PictureTool.Part tool, System.Numerics.Vector3 rgb)
        => Occurrence(coverage, tool).Map(static held => held.Layer)
            .Bind(static layer => layer.Source is CoverageSource.Color color ? Some(color.Range) : None).Match(
                Some: range => range.Around(rgb).Map(static next => new CoverageSource.Color(next)),
                None: () => CoverageSource.Color.Hue(rgb, width: 1f / 8f, feather: 1f / 24f)).ToOption()
            .Map(color => Edited(coverage, tool, prior =>
                Some(prior.IfNone(() => new CoverageLayer(color)) with { Source = color with { FromSource = true } })));

    private static Widget PartGradient(WidgetState<DarkroomState> room, Rectangle3d sheet, PictureTool.Part tool, Effect effect) {
        CultureInfo culture = LocalText.Culture;
        CoverageLayer layer = GradientLayer(effect.Where, tool);
        Bound<UnitLine> line = room.Of(DarkroomState.Control(effect.Id, PartKey(tool),
            DarkroomWords.Write(culture, "Part.Gradient"), Scale.Free,
            current => GradientLayer(current.Where, tool).Source is CoverageSource.Ramp ramp ? Some(ramp.Along) : None,
            (current, along) => current with {
                Where = Edited(current.Where, tool, prior => Some(prior.IfNone(() => GradientLayer(current.Where, tool)) with { Source = new CoverageSource.Ramp(along) })),
            }));
        UnitLine place = line.Value.IfNone(CoverageControls.DefaultRamp.Along);
        Fraction Kept(Fraction value) {
            Fraction response = layer.Response.At(value);
            return layer.Inverted ? Fraction.Clamped(1f - (float)response) : response;
        }

        Fraction first = Kept(Fraction.MinValue);
        Fraction last = Kept(Fraction.MaxValue);
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        Widget Label(UnitPoint at, Fraction value) => new WidgetPart(new Primitive.Label(
            format.Write(Scale.Percent.Notation, (float)value), sheet.PointAt(at)) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label };
        return CoverageControls.RampAxis(sheet, line, place, (float)first > (float)last) + Label(place.From, first) + Label(place.To, last);
    }

    private static (Widget Handles, Option<PictureKind> Picture) Sampled(WidgetState<DarkroomState> room, GradedFrame frame, Effect effect, PictureTool.Part tool,
        string action, Func<Coverage, FrameSample, Option<Coverage>> change, Func<Option<FrameSample>, bool, Option<(string Title, string Detail)>> caption) {
        Widget press = DarkroomModel.PickSurface(room, frame, PartKey(tool), action, (state, at) =>
            frame.At(at).Fold<Fin<DarkroomState>>(state, (current, sample) =>
                state.Edited(effect.Id, held => held with { Where = change(held.Where, sample).IfNone(held.Where) })));
        return (from session in room.Session
                from at in session.Spot.Bind(room.Value.Picture.Projected)
                let sample = frame.At(at)
                let after = sample.Bind(held => change(effect.Where, held))
                let captioned = caption(sample, after.IsSome).Map(words => PickCaption(words.Title, words.Detail, frame.Camera.Sheet.PointAt(at)))
                select (press + captioned.IfNone(Widget.Empty), Preview(room.Value, frame, effect.Id, after.IfNone(effect.Where))))
            .IfNone((press, Preview(room.Value, frame, effect.Id, effect.Where)));
    }

    internal static Widget PickCaption(string action, string detail, Point3d at) {
        Readout heading = ((Readout)action).Weighted(Rhino.DocObjects.Font.FontWeight.Semibold);
        Readout plate = detail.Length is 0 ? heading : heading + (Readout)$"\n{detail}";
        return new WidgetPart(new Primitive.Grip(at) { Marker = Some(GripUserInterfaceObjectShape.Circle) }) { Role = WidgetRole.Handle }
            + new WidgetPart(new Primitive.Label(plate, at) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label };
    }

    private static Option<PictureKind> Preview(DarkroomState room, GradedFrame frame, Guid effect, Coverage coverage, bool dim = true)
        => Some<PictureKind>(coverage switch {
            { Layers.IsEmpty: true } => new PictureKind.Graded(room.EffectiveStack),
            var supported when supported.Needs.Guides.ForAll(guide => frame.Channels.Exists(channel => channel == guide.Channel))
                => new PictureKind.Isolated(room.EffectiveStack, supported, DimOutside: dim, CoverageControls.Outline) { Effect = Some(effect) },
            _ => new PictureKind.Graded(room.EffectiveStack),
        });

    private static Key PartKey(PictureTool.Part tool) => new Key.Ordinal((uint)tool.Occurrence).Under(new Key.Named(tool.By.Caption))
        .Under(new Key.Named(nameof(PictureTool.Part))).Under(DarkroomInterface.KeyOf(tool.Effect));

    // --- [ROWS]

    internal static Seq<Row<DarkroomState>> Rows(DarkroomState room, PictureTool.Part tool, Effect effect) {
        Coverage mask = effect.Where;
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        CoverageLayer light = LightLayer(effect.Where, tool);
        IO<Unit> Select(DarkroomState state, PartBy mode, int occurrence)
            => DarkroomState.Write(state.Document, view => view.Held<PictureTool.Part>().Exists(active => active.Effect == tool.Effect)
                ? view with { Preview = None, Tool = Some<PictureTool>(tool with { By = mode, Occurrence = occurrence }) } : view);
        Seq<Row<DarkroomState>> modes = toSeq(PartBy.Items).Filter(mode => Available(room, mode))
            .Map(Row<DarkroomState> (mode) => Row.Run<DarkroomState>(DarkroomWords.Write(culture, mode.Caption), state => Select(state, mode, mode == tool.By ? tool.Occurrence : 0)) with {
                Emphasis = mode == tool.By ? Emphasis.Primary : Emphasis.Standard,
            });
        Seq<(CoverageLayer Layer, int Index)> matching = Matches(mask, tool.By).Strict();
        Seq<Row<DarkroomState>> sources = matching.Count > 1 ? matching.Map<Row<DarkroomState>>((held, at) =>
            Row.Run<DarkroomState>(string.Join(" · ", (at + 1).ToString(culture), Title(room, new Coverage(held.Layer), brief: true)),
                state => Select(state, tool.By, at)) with { Emphasis = at == tool.Occurrence ? Emphasis.Primary : Emphasis.Standard }) : [];
        Option<UnitsNet.Length> start = room.Picture.Frame.Bind(static frame => frame.DepthRange).Map(static range => (range.Near + range.Far) / 2d);
        Option<CoverageLayer> Present(Coverage coverage) => Occurrence(coverage, tool).Map(static held => held.Layer);
        Option<CoverageLayer> Selected(Coverage coverage)
            => Present(coverage) || (tool.By == PartBy.Light ? Some(LightLayer(coverage, tool))
                : tool.By == PartBy.Distance ? start.Map(at => DistanceLayer(coverage, tool, at))
                : tool.By == PartBy.Gradient ? Some(GradientLayer(coverage, tool)) : None);
        Seq<Row<DarkroomState>> inversion = Selected(effect.Where).Filter(_ => Available(room, tool.By)).Map<Row<DarkroomState>>(picked =>
            Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Part.Invert"), state => state.Edited(effect.Id, current =>
                Selected(current.Where).Fold(current, (held, layer) =>
                    held with { Where = Edited(held.Where, tool, _ => Some(layer with { Inverted = !layer.Inverted })) }))) with {
                Emphasis = picked.Inverted ? Emphasis.Primary : Emphasis.Standard,
            }).ToSeq();
        Seq<Row<DarkroomState>> bands = Some(light.Source).Filter(_ => tool.By == PartBy.Light && Available(room, tool.By))
            .Bind(static source => source is CoverageSource.Light value ? Some(value) : None).Map<Row<DarkroomState>>(value =>
                Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Part.LightBand"), state => state.Edited(effect.Id, current => {
                    CoverageLayer held = LightLayer(current.Where, tool);
                    return current with {
                        Where = Edited(current.Where, tool, _ => Some(held.Source is CoverageSource.Light lightKey
                            ? held with { Source = lightKey with { Levels = Band(lightKey.Levels) } } : held))
                    };
                })) with { Emphasis = IsBand(value.Levels) ? Emphasis.Primary : Emphasis.Standard }).ToSeq();
        return [
            CoverageControls.Title(nameof(PictureTool.Part), tool.By == PartBy.Distance && mask.Layers.Exists(static layer => layer.Source is CoverageSource.Distance)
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
            .. sources,
            .. Present(mask).Bind(static layer => layer.Source is CoverageSource.Materials { Ids.IsEmpty: false } materials ? Some(materials.Ids) : None)
                .Map<Row<DarkroomState>>(ids => Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Part.InspectMaterials"), state =>
                    DarkroomInterface.InspectMaterials(state.Document, ids, culture))).ToSeq(),
            .. !matching.IsEmpty && tool.Occurrence < matching.Count ? Seq<Row<DarkroomState>>(
                Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Part.AddOwner", ("name", DarkroomWords.Write(culture, tool.By.Caption))),
                    state => Select(state, tool.By, state.Stack.Find(effect.Id).Map(current => Matches(current.Where, tool.By).Count).IfNone(matching.Count)))) : [],
            .. bands,
            .. inversion,
            .. Occurrence(mask, tool).Filter(static held => held.Index > 0).Map<Row<DarkroomState>>(_ =>
                Row.Choose<DarkroomState, MaskOperation>(DarkroomWords.Write(culture, "Part.Combine"), static _ => toSeq(MaskOperation.Items),
                    (state, operation) => state.Edited(effect.Id, current => Present(current.Where).Fold(current, (held, layer) => held with {
                        Where = Edited(held.Where, tool, _ => Some(layer with { Operation = operation })),
                    }))) with {
                    Face = (_, operation) => new Item<MaskOperation>(operation.Map(add: DarkroomWords.Write(culture, "Part.Union"),
                        subtract: DarkroomWords.Write(culture, "Part.Subtract"), multiply: DarkroomWords.Write(culture, "Part.Intersect"))),
                }).ToSeq(),
            .. Present(mask).Map<Row<DarkroomState>>(_ => Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Part.ClearSource"),
                state => state.Edited(effect.Id, current => current with {
                    Where = Edited(current.Where, tool, static _ => None),
                }))).ToSeq(),
            Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Part.Whole"), state => CoverageControls.Leaving(state,
                effect.Id, static current => current with { Where = Coverage.Whole })),
            CoverageControls.Done,
        ];
    }

    private static bool IsBand(LevelRange range) => float.IsFinite(range.Low) && float.IsFinite(range.High);

    private static LevelRange Band(LevelRange range)
        => (float.IsFinite(range.Low), float.IsFinite(range.High)) switch {
            (true, true) => new LevelRange(range.Low, float.PositiveInfinity),
            (false, true) => new LevelRange(CoverageControls.LightAt(double.Max(CoverageControls.LightStops.Low.At, CoverageControls.StopsAt(range.High) - 2d)), range.High),
            (true, false) => new LevelRange(range.Low, CoverageControls.LightAt(double.Min(CoverageControls.LightStops.High.At, CoverageControls.StopsAt(range.Low) + 2d))),
            (false, false) => new LevelRange(CoverageControls.LightAt(-2d), CoverageControls.LightAt(2d)),
        };

    // --- [TEXT]

    internal static string Title(DarkroomState room, Coverage coverage, bool brief = false)
        => coverage switch {
            { Layers: [CoverageLayer { Source: CoverageSource.Distance distance } edge] }
                when CoverageControls.IsDistanceEdge(distance.Near, distance.Far)
                => PartDistanceText(RhinoQuantities.Of(room.Document), edge, distance.Near),
            var mask => mask.Title(id => Some(room.OwnerName(id)), length => Distance(room, length), brief),
        };

    private static string PartDistanceText(QuantityFormat format, CoverageLayer layer, UnitsNet.Length at)
        => DarkroomWords.Write(format.Culture, layer.Inverted ? "Part.WithinDistance" : "Part.BeyondDistance",
            ("distance", format.Write(CoverageControls.DistanceScale.Notation, at.Meters.ToDouble())));

    internal static string Distance(DarkroomState room, UnitsNet.Length at) => RhinoQuantities.Of(room.Document).Write(CoverageControls.DistanceScale.Notation, at.Meters.ToDouble());
}
