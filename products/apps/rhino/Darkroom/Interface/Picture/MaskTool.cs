using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using System.Globalization;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rhino.UI;

namespace Darkroom.Interface.Picture;

internal static class MaskTool {
    internal static DarkroomView Open(DarkroomState room, Effect effect)
        => DarkroomPanes.OpenTool(room, new PictureTool.Part(effect.Id, toSeq(PartBy.Items)
            .Filter(mode => Available(room, mode))
            .Find(mode => effect.Where.Layers.Exists(layer => mode.Matches(layer.Source)))
            .IfNone(() => toSeq(PartBy.Items).Find(mode => Available(room, mode)).IfNone(PartBy.Light))));

    private static Coverage Toggled(Coverage current, PartBy mode, FrameSample sample)
        => Id(mode, sample).Fold(current, (held, id) => held.Edited(layer => mode.Matches(layer.Source), prior => prior.Match(
            Some: layer => {
                Seq<Guid> ids = OwnerIds(layer.Source);
                Seq<Guid> changed = ids.Exists(owner => owner == id) ? ids.Filter(owner => owner != id).Strict() : ids.Add(id);
                return Some(changed).Filter(static owners => !owners.IsEmpty).Map(owners => layer with { Source = OwnerSource(mode, owners) });
            },
            None: () => Some(new CoverageLayer(OwnerSource(mode, [id]))))));

    private static Option<Guid> Id(PartBy mode, FrameSample sample)
        => mode.Map(material: sample.Material, @object: sample.Object, light: None, distance: None, hue: None, gradient: None);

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

    internal static (Widget Handles, Option<PictureKind> Picture) Drawn(WidgetState<DarkroomState> room, GradedFrame frame, PictureTool.Part tool, Effect effect) {
        QuantityFormat quantities = RhinoQuantities.Of(room.Document);
        (Widget, Option<PictureKind>) Isolated(Widget handles, bool dim = true)
            => (handles, Preview(room.Value, frame, effect.Id, effect.Where, dim));
        return Available(room.Value, tool.By) ? tool.By.Switch<(Widget, Option<PictureKind>)>(
            material: () => Picking(room, frame, tool.By, effect),
            @object: () => Picking(room, frame, tool.By, effect),
            light: () => Isolated(CoverageControls.LightBar(frame.Camera.Sheet, Seq(true, false)
                .Map(first => room.Of(PartLight(quantities.Culture, effect.Id, first))).Filter(static bound => bound.Value.IsSome))),
            distance: () => (from range in frame.DepthRange
                             let start = (range.Near + range.Far) / 2d
                             let layer = DistanceLayer(effect.Where, start)
                             select Isolated(CoverageControls.FloorLines(frame, room.Of(PartDistance(quantities.Culture, effect.Id, start)),
                                 (at, _) => PartDistanceText(quantities, layer, at)), dim: false)).IfNone(() => Isolated(Widget.Empty)),
            hue: () => Coloring(room, frame, effect),
            gradient: () => Isolated(PartGradient(room, frame.Camera.Sheet, effect)))
            : Isolated(Widget.Empty);
    }

    private static (Widget Handles, Option<PictureKind> Picture) Coloring(WidgetState<DarkroomState> room, GradedFrame frame, Effect effect) {
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        string action = DarkroomWords.Write(culture, "Part.SampleHue");
        return Sampled(room, frame, effect, PartBy.Hue, action,
            (current, sample) => sample.SceneRgb.Filter(HueRange.HasHue).Bind(rgb => WithHue(current, rgb)),
            (_, changed) => Some((changed ? action : DarkroomWords.Write(culture, "Part.NoHue"), "")));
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
                => new PictureKind.Isolated(room.EffectiveStack, supported, DimOutside: dim, CoverageControls.Outline) { Effect = Some(effect) },
            _ => new PictureKind.Graded(room.EffectiveStack),
        });

    private static (Widget Handles, Option<PictureKind> Picture) Picking(WidgetState<DarkroomState> room, GradedFrame frame, PartBy mode, Effect effect) {
        DarkroomState state = room.Value;
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        string edit = DarkroomWords.Write(culture, "Part.Title", ("effect", effect.Kind.Name));
        return Sampled(room, frame, effect, mode, edit,
            (current, sample) => Id(mode, sample).Map(_ => Toggled(current, mode, sample)),
            (sample, _) => sample.Bind(reading => Id(mode, reading).Match(
                Some: id => Some(Caption(id, reading)),
                None: () => (mode == PartBy.Material ? reading.SharedMaterialId : reading.SharedObjectId)
                    ? Some((DarkroomWords.Write(culture, "Part.SharedId"), "")) : None)));

        (string Action, string Detail) Caption(Guid id, FrameSample sample) {
            Option<CoverageLayer> layer = effect.Where.Layers.Find(layer => mode.Matches(layer.Source));
            bool selected = layer.Exists(held => OwnerIds(held.Source).Contains(id));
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

    private static (Widget Handles, Option<PictureKind> Picture) Sampled(WidgetState<DarkroomState> room, GradedFrame frame, Effect effect, PartBy mode,
        string action, Func<Coverage, FrameSample, Option<Coverage>> change, Func<Option<FrameSample>, bool, Option<(string Title, string Detail)>> caption) {
        Widget press = DarkroomModel.PickSurface(room, frame, PartKey(effect.Id, mode), action, (state, at) =>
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

    private static Key PartKey(Guid effect, PartBy mode) => new Key.Named(mode.ToString())
        .Under(new Key.Named(nameof(PictureTool.Part))).Under(DarkroomInterface.KeyOf(effect));

    internal static Widget PickCaption(string action, string detail, Point3d at) {
        Readout heading = ((Readout)action).Weighted(Rhino.DocObjects.Font.FontWeight.Semibold);
        Readout plate = detail.Length is 0 ? heading : heading + (Readout)$"\n{detail}";
        return new WidgetPart(new Primitive.Grip(at) { Marker = GripUserInterfaceObjectShape.Circle }) { Role = WidgetRole.Handle }
            + new WidgetPart(new Primitive.Label(plate, at) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label };
    }

    internal static Seq<Row<DarkroomState>> Rows(DarkroomState room, PictureTool.Part tool, Effect effect) {
        Coverage mask = effect.Where;
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        CoverageLayer light = LightLayer(effect.Where);
        Seq<Row<DarkroomState>> modes = toSeq(PartBy.Items).Filter(mode => Available(room, mode))
            .Map(Row<DarkroomState> (mode) => Row.Run<DarkroomState>(DarkroomWords.Write(culture, mode.Caption), state => DarkroomState.Write(state.Document, view =>
                        view.Held<PictureTool.Part>().Exists(active => active.Effect == tool.Effect)
                            ? view with { Preview = None, Tool = Some<PictureTool>(tool with { By = mode }) } : view)) with {
                Emphasis = mode == tool.By ? Emphasis.Primary : Emphasis.Standard,
            });
        Option<UnitsNet.Length> start = room.Picture.Frame.Bind(static frame => frame.DepthRange).Map(static range => (range.Near + range.Far) / 2d);
        Option<CoverageLayer> Present(Coverage coverage) => coverage.Layers.Find(layer => tool.By.Matches(layer.Source));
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
                    Where = current.Where.Edited(layer => tool.By.Matches(layer.Source), static _ => None),
                }))).ToSeq(),
            Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Part.Whole"), state => CoverageControls.Leaving(state,
                effect.Id, static current => current with { Where = Coverage.Whole })),
            CoverageControls.Done,
        ];
    }

    internal static bool Available(DarkroomState room, PartBy mode) => room.Picture.Frame.Exists(mode.Available);

    private static bool IsBand(LevelRange range) => float.IsFinite(range.Low) && float.IsFinite(range.High);

    private static LevelRange Band(LevelRange range)
        => (float.IsFinite(range.Low), float.IsFinite(range.High)) switch {
            (true, true) => new LevelRange(range.Low, float.PositiveInfinity),
            (false, true) => new LevelRange(CoverageControls.LightAt(double.Max(CoverageControls.LightStops.Low.At, CoverageControls.StopsAt(range.High) - 2d)), range.High),
            (true, false) => new LevelRange(range.Low, CoverageControls.LightAt(double.Min(CoverageControls.LightStops.High.At, CoverageControls.StopsAt(range.Low) + 2d))),
            (false, false) => new LevelRange(CoverageControls.LightAt(-2d), CoverageControls.LightAt(2d)),
        };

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

    private static CoverageLayer GradientLayer(Coverage where)
        => where.Layers.Find(static layer => layer.Source is CoverageSource.Ramp).IfNone(static () => new CoverageLayer(CoverageControls.DefaultRamp));

    private static Widget PartGradient(WidgetState<DarkroomState> room, Rectangle3d sheet, Effect effect) {
        CultureInfo culture = LocalText.Culture;
        CoverageLayer layer = GradientLayer(effect.Where);
        Bound<UnitLine> line = room.Of(DarkroomState.Control(effect.Id, new Key.Named(nameof(CoverageSource.Ramp)).Under(new Key.Named(nameof(PictureTool.Part))),
            DarkroomWords.Write(culture, "Part.Gradient"), Scale.Free,
            current => GradientLayer(current.Where).Source is CoverageSource.Ramp ramp ? Some(ramp.Along) : None,
            (current, along) => current with {
                Where = SetMaskLayer(current.Where, GradientLayer(current.Where) with { Source = new CoverageSource.Ramp(along) }),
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

    private static CoverageLayer LightLayer(Coverage where)
        => where.Layers.Find(static layer => PartBy.Light.Matches(layer.Source)).IfNone(static () => new CoverageLayer(CoverageSource.Light.Default));

    private static Property<DarkroomState, double> PartLight(CultureInfo culture, Guid id, bool first)
        => DarkroomState.Control(id, new Key.Ordinal(first ? 0u : 1u)
                .Under(new Key.Named(nameof(CoverageSource.Light))).Under(new Key.Named(nameof(PictureTool.Part))),
            DarkroomWords.Write(culture, "Pill.Light"), CoverageControls.LightStops,
            effect => LightLayer(effect.Where).Source is CoverageSource.Light light
                ? Optional(first ? light.Levels.Low : light.Levels.High).Filter(float.IsFinite).Map(CoverageControls.StopsAt) : None,
            (effect, stops) => {
                CoverageLayer layer = LightLayer(effect.Where);
                CoverageSource.Light light = layer.Source is CoverageSource.Light held ? held : CoverageSource.Light.Default;
                return effect with { Where = SetMaskLayer(effect.Where, CoverageControls.LightEnded(layer, light, first ? 0 : 1, stops)) };
            });

    private static CoverageLayer DistanceLayer(Coverage where, UnitsNet.Length start)
        => where.Layers.Find(static layer => PartBy.Distance.Matches(layer.Source))
            .IfNone(() => new CoverageLayer(CoverageControls.DistanceEdge(start)));

    private static Property<DarkroomState, (UnitsNet.Length Near, UnitsNet.Length Far)> PartDistance(CultureInfo culture, Guid id, UnitsNet.Length start)
        => DarkroomState.Control<(UnitsNet.Length Near, UnitsNet.Length Far)>(id, new Key.Named(nameof(CoverageSource.Distance)).Under(new Key.Named(nameof(PictureTool.Part))),
            DarkroomWords.Write(culture, "Pill.Distance"), CoverageControls.DistanceScale,
            effect => {
                (UnitsNet.Length near, UnitsNet.Length far) = CoverageControls.DistanceEnds(DistanceLayer(effect.Where, start));
                return Some((Near: near, Far: CoverageControls.IsDistanceEdge(near, far) ? near : far));
            },
            (effect, pair) => {
                CoverageLayer layer = DistanceLayer(effect.Where, start);
                (UnitsNet.Length near, UnitsNet.Length far) = CoverageControls.DistanceEnds(layer);
                bool edge = CoverageControls.IsDistanceEdge(near, far);
                return effect with { Where = SetMaskLayer(effect.Where, edge ? layer with { Source = CoverageControls.DistanceEdge(pair.Near) } : CoverageControls.DistanceEnded(layer, pair)) };
            });

    private static Coverage SetMaskLayer(Coverage current, CoverageLayer next)
        => current.Edited(layer => layer.Source.GetType() == next.Source.GetType()
            && (layer.Source is not CoverageSource.Light light || light.Channel == EdgeChannel.Luma), _ => Some(next));
}
