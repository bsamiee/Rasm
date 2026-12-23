using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using System.Globalization;
using Darkroom.Queue.Planning;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia;

namespace Darkroom.Interface.Picture;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class VariationTool {
    internal static Fin<IO<Unit>> Open(DarkroomState room, Effect effect, Key setting)
        => EffectVariation.Of(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting)).Bind(slots =>
            (slots.Layers(effect).IsEmpty && !EffectVariation.HasMotion(effect, slots.Value.Key) && slots.Mode(effect) != VaryBy.Unlike
                ? EffectVariation.Switched(effect, setting, VaryBy.Place, None)
                : effect).Map(next => when(next != effect, room.Apply(new EffectEdit.Replace(next))).As()
                    >> DarkroomState.Write(room.Document, view => view with { Tool = Some<PictureTool>(new PictureTool.Vary(effect.Id, setting)), Preview = None })));

    internal static Seq<Row<DarkroomState>> Rows(DarkroomState room, PictureTool.Vary tool, Effect effect) {
        Option<EffectVariation> setting = EffectVariation.Of(effect, tool.Setting);
        VaryBy mode = setting.Map(slots => slots.Mode(effect)).IfNone(VaryBy.Place);
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        Option<AnimationSeries> series = room.Chosen.Bind(static entry => entry.Series).Filter(static take => take.Count > 1 && take.Rate is > 0d and < double.PositiveInfinity);
        Option<NodaTime.Duration> length = series.Map(static take => NodaTime.Duration.FromSeconds((take.Count - 1d) / take.Rate));
        Option<UnitsNet.Length> depth = room.Picture.Sample(room.View.Spot).Bind(static result => result.Distance);
        Seq<Property<Effect, float>> scatter = EffectVariation.ScatterSettings(effect, tool.Setting);
        Option<string> range = setting.Bind(slots => slots.Range(effect, format));
        Seq<Row<DarkroomState>> frames = (from take in series
                                          from keys in setting.Bind(slots => EffectVariation.KeysAt(effect, slots.Value.Key))
                                          select EndpointRows(effect.Id, tool.Setting).Add(FrameTrack(tool.Setting, take.Count, take.Rate, keys))).IfNone([]);
        Option<string> Refusal(VaryBy choice) => (choice == VaryBy.Frames && length.IsNone, choice == VaryBy.Distance && !MaskTool.Available(room, PartBy.Distance)) switch {
            (true, _) => Some(DarkroomWords.Write(format.Culture, "Refusal.Vary.Single")),
            (_, true) => Some(DarkroomWords.Write(format.Culture, "Refusal.Vary.Depth")),
            _ => None,
        };
        return [
            CoverageControls.Title(nameof(PictureTool.Vary), string.Join(' ', effect.Kind.Name, setting.Map(static slots => slots.Value.Name).IfNone(tool.Setting.Identifier)), range),
            .. toSeq(VaryBy.Items).Filter(choice => choice != VaryBy.Unlike || !scatter.IsEmpty)
                .Map(Row<DarkroomState> (choice) => {
                    Option<string> refusal = Refusal(choice);
                    return Row.Change<DarkroomState>(DarkroomWords.Write(format.Culture, choice.Caption),
                        state => refusal.Match<Fin<DarkroomState>>(Some: static reason => Error.New(reason),
                            None: () => state.Edited(effect.Id, current => EffectVariation.Switched(current, tool.Setting, choice, depth, length)))) with {
                        Emphasis = choice == mode ? Emphasis.Primary : Emphasis.Standard,
                        Help = refusal,
                    };
                }),
            .. mode == VaryBy.Unlike ? ScatterRows(effect.Id, scatter) : mode == VaryBy.Frames ? frames : [],
            Row.Change<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Vary.Swap"), state => state.Edited(effect.Id, current => EffectVariation.Swapped(current, tool.Setting))) with {
                Shown = _ => range.IsSome && mode != VaryBy.Unlike && (mode != VaryBy.Frames || length.IsSome),
            },
            Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Vary.One"), state => CoverageControls.Leaving(state, effect.Id, current => EffectVariation.Flattened(current, tool.Setting))),
            CoverageControls.Done,
        ];
    }

    internal static Widget Drawn(WidgetState<DarkroomState> room, GradedFrame frame, Key setting, Effect effect)
        => EffectVariation.Of(effect, setting).Filter(slots => slots.Mode(effect) != VaryBy.Frames && slots.Mode(effect) != VaryBy.Unlike)
            .Bind(slots => slots.Layers(effect).Head).Map(layer => layer.Source switch {
                CoverageSource.Ramp ramp => Ramp(room, frame.Camera.Sheet, effect, setting, ramp),
                CoverageSource.Distance range when MaskTool.Available(room.Value, PartBy.Distance) => CoverageControls.FloorLines(frame, room.Of(VaryingSource<CoverageSource.Distance, (UnitsNet.Length Near, UnitsNet.Length Far)>(
                    effect.Id, setting, new Key.Named(nameof(CoverageSource.Distance)), nameof(CoverageSource.Distance), CoverageControls.DistanceScale, range,
                    static (_, source) => Some((source.Near, source.Far)), static (current, _, pair) => CoverageControls.DistanceEnded(current, pair))),
                    (at, first) => DarkroomWords.Write(LocalText.Culture, "Vary.AtDistance", ("value",
                        EndText(room.Value, effect, setting, first)), ("distance", MaskTool.Distance(room.Value, at)))),
                CoverageSource.Light light => Lights(room, frame.Camera.Sheet, effect.Id, setting, light),
                CoverageSource.Clouds clouds => Patches(room, frame.Camera.Sheet, effect.Id, setting, clouds),
                CoverageSource.Shape or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Color or CoverageSource.Peaks or CoverageSource.Elevation or CoverageSource.Distance
                    or CoverageSource.Sky or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject => Widget.Empty,
            }).IfNone(Widget.Empty);

    private static Widget Ramp(WidgetState<DarkroomState> room, Rectangle3d sheet, Effect effect, Key setting, CoverageSource.Ramp initial) {
        Bound<UnitLine> line = room.Of(VaryingSource<CoverageSource.Ramp, UnitLine>(effect.Id, setting, new Key.Named(nameof(CoverageSource.Ramp.Along)),
            DarkroomWords.Write(RhinoQuantities.Of(room.Document).Culture, "Vary.Place"), Scale.Free, initial,
            static (_, source) => Some(source.Along), static (layer, source, along) => layer with { Source = source with { Along = along } }));
        UnitLine place = line.Value.IfNone(initial.Along);
        bool firstStrong = EffectVariation.Of(effect, setting).Bind(slots => slots.EndValues(effect)).Exists(ends => double.Abs(ends.First) > double.Abs(ends.Second));
        return CoverageControls.RampAxis(sheet, line, place, firstStrong) + ViewEnds(room, sheet, effect.Id, setting, place);
    }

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
                Input = new PartInput.Hold(new Drag(new Rasm.RhinoCommon.Widgets.Interaction.Motion.Translate(value, new Plane(at, sheet.Plane.XAxis), Axes.Z))),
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
                return Timeline.ReadOnly(key, bound.Name, plane, marks, static mark => new Key.Ordinal((uint)mark.Ordinal),
                    static mark => new Cue.Point(mark.Frame) { Role = StyleRole.Mark }) with {
                    Playhead = bound.Focused(static frame => Some((float)frame), (_, moved)
                        => int.Clamp(int.CreateSaturating(float.Round(moved, MidpointRounding.AwayFromZero)), 0, last)),
                    TrackHeight = Some<Metric>(new Metric.Points(23f)),
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(168f)), Sizing.Content),
                };
            }),
        };

    private static Property<DarkroomState, double> Endpoint(Guid id, Key setting, int index)
        => DarkroomState.Control(id, setting.Under(new Key.Ordinal((uint)index)), index is 0 ? "A" : "B", Scale.Free,
            effect => EffectVariation.Of(effect, setting).Bind(slots => slots.EndValues(effect)).Map(pair => index is 0 ? pair.First : pair.Second),
            (effect, value) => from slots in EffectVariation.Of(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting))
                               from prior in slots.EndValues(effect).ToFin(Fault.Of(SkiaReason.Unfit, setting))
                               from next in slots.WrittenEnds(effect, index is 0 ? (value, prior.Second) : (prior.First, value))
                               select next) with {
            Domain = room => new Domain<double>.Measured(room.Stack.Find(id).Bind(effect => EffectVariation.Of(effect, setting)
                .Map(slots => slots.Value.Measure(effect).IfNone(Scale.Free))).IfNone(Scale.Free)),
        };

    private static string EndText(DarkroomState room, Effect effect, Key setting, bool first)
        => (from slots in EffectVariation.Of(effect, setting)
            from ends in slots.EndValues(effect)
            select RhinoQuantities.Of(room.Document).Write(slots.Value.Measure(effect).IfNone(Scale.Free).Notation, first ? ends.First : ends.Second)).IfNone(setting.Identifier);

    private static Widget Lights(WidgetState<DarkroomState> room, Rectangle3d sheet, Guid id, Key setting, CoverageSource.Light initial)
        => CoverageControls.LightBar(sheet, Seq<(string Label, Func<LevelRange, float> Read)>(("A", static range => range.Low), ("B", static range => range.High))
            .Map((end, index) => room.Of(VaryingSource<CoverageSource.Light, double>(id, setting, new Key.Ordinal((uint)index), end.Label, CoverageControls.LightStops, initial,
                (_, light) => Some(CoverageControls.StopsAt(end.Read(light.Levels))), (layer, light, stops) => CoverageControls.LightEnded(layer, light, index, stops)))));

    private static Widget Patches(WidgetState<DarkroomState> room, Rectangle3d sheet, Guid id, Key setting, CoverageSource.Clouds initial) {
        CultureInfo culture = RhinoQuantities.Of(room.Document).Culture;
        Bound<float> size = room.Of(VaryingSource<CoverageSource.Clouds, float>(id, setting, new Key.Named(nameof(NoiseSource.ScaleX)),
            DarkroomWords.Write(culture, "Vary.PatchSize"), Scale.Percent.Within(0.01d, 1d), initial,
            static (_, clouds) => Some((float)clouds.Noise.ScaleX),
            static (layer, clouds, next) => Resized(clouds, next).Map(source => layer with { Source = source })));
        Bound<float> softness = room.Of(VaryingSource<CoverageSource.Clouds, float>(id, setting, new Key.Named(nameof(Octaves.Roughness)),
            DarkroomWords.Write(culture, "Vary.Softness"), Scale.Percent, initial,
            static (_, clouds) => clouds.Noise.Basis is NoiseBasis.Perlin perlin ? Some(1f - perlin.Noise.Octaves.Roughness) : None,
            static (layer, clouds, next) => Softened(clouds, next).Map(source => layer with { Source = source })));
        Plane plane = sheet.Plane with { Origin = sheet.PointAt(0.5d, 0.5d) };
        return Handles.Radius(size, plane, 12d, 104d)
            + softness.Value.Map(_ => (Widget)Handles.Along(softness,
                new LineCurve(sheet.PointAt(0.4d, 0.27d), sheet.PointAt(0.6d, 0.27d)))).IfNone(Widget.Empty);
    }

    private static Fin<CoverageSource.Clouds> Resized(CoverageSource.Clouds clouds, float width)
        => ShortSideLength.TryCreate(width, out ShortSideLength? next, out Fault<ImagingReason>? fault)
            ? clouds.Noise.Rescaled(next).Map(noise => clouds with { Noise = noise })
            : fault;

    private static Fin<CoverageSource.Clouds> Softened(CoverageSource.Clouds clouds, float share)
        => clouds.Noise.Basis is NoiseBasis.Perlin { Noise: var noise }
            ? noise.WithRoughness(1f - share).Map(basis => clouds with { Noise = clouds.Noise with { Basis = new NoiseBasis.Perlin(basis) } })
            : clouds;

    private static Property<DarkroomState, TValue> VaryingSource<TSource, TValue>(
        Guid id, Key setting, Key control, string name, Scale scale, TSource initial,
        Func<CoverageLayer, TSource, Option<TValue>> read, Func<CoverageLayer, TSource, TValue, Fin<CoverageLayer>> write)
        where TSource : CoverageSource where TValue : notnull
        => DarkroomState.Control(id, control.Under(setting), name, scale,
            effect => ReadSource(EffectVariation.Layers(effect, setting), initial, read),
            (effect, value) => from slots in EffectVariation.Of(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting))
                               let layers = slots.Layers(effect)
                               from current in layers.Head.Bind(static layer => layer.Source is TSource source ? Some((Layer: layer, Source: source)) : None)
                                   .ToFin(Fault.Of(SkiaReason.Unfit, setting))
                               from next in write(current.Layer, current.Source, value)
                               from written in slots.Put(effect, new Coverage(next.Cons(layers.Skip(1))))
                               select written);

    private static Option<TValue> ReadSource<TSource, TValue>(Seq<CoverageLayer> layers, TSource initial, Func<CoverageLayer, TSource, Option<TValue>> read)
        where TSource : CoverageSource where TValue : notnull {
        (CoverageLayer layer, TSource source) = Selected(layers, initial);
        return read(layer, source);
    }

    private static (CoverageLayer Layer, TSource Source) Selected<TSource>(Seq<CoverageLayer> layers, TSource initial) where TSource : CoverageSource
        => layers.Head.Bind(static layer => layer.Source is TSource source ? Some((layer, source)) : None)
            .IfNone(() => (new CoverageLayer(initial), initial));
}
