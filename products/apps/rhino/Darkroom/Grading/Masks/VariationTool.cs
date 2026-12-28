using System.Globalization;
using Darkroom.Pictures;
using Darkroom.Queue.Planning;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Darkroom.Grading.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class VariationTool {
    internal static Fin<IO<Unit>> Open(Workspace workspace, Effect effect, Key setting)
        => Varied(effect, setting).Bind(varied =>
            (varied.By.IsNone ? varied.Driven(new VariationSource.Area(CoverageControls.DefaultRamp)) : effect).Map(next => when(next != effect, workspace.Apply(new EffectEdit.Replace(next))).As()
                    >> Workspace.Write(workspace.Document, view => view with { Tool = Some<PictureTool>(new PictureTool.Vary(effect.Id, setting)), Preview = None })));

    // --- [CHOICES]

    private static Fin<EffectVariation> Varied(Effect effect, Key setting) => EffectVariation.Of(effect, setting).ToFin(Fault.Of(FinishingReason.Missing, setting));

    private static VaryBy Mode(VariationSource by)
        => by switch {
            VariationSource.Time => VaryBy.Frames,
            VariationSource.Element => VaryBy.Unlike,
            VariationSource.Area { Source: CoverageSource.Distance } => VaryBy.Distance,
            VariationSource.Area { Source: CoverageSource.Light } => VaryBy.Light,
            VariationSource.Area { Source: CoverageSource.Clouds } => VaryBy.Patches,
            VariationSource.Area => VaryBy.Place,
        };

    private static Fin<Effect> Switched(Effect effect, Key setting, VaryBy mode, Option<UnitsNet.Length> depth, Option<NodaTime.Duration> length)
        => from varied in Varied(effect, setting)
           from source in mode.Map<Fin<VariationSource>>(
               place: new VariationSource.Area(CoverageControls.DefaultRamp),
               distance: new VariationSource.Area(depth.Filter(at => at > UnitsNet.Length.FromMeters(2d))
                   .Map(at => new CoverageSource.Distance(at / 2d, at * 1.5d)).IfNone(CoverageSource.Distance.Default)),
               light: new VariationSource.Area(CoverageSource.Light.Default with {
                   Levels = new LevelRange(CoverageControls.LightAt(-2d), CoverageControls.LightAt(2d)),
                   LuminanceRamp = true,
               }),
               patches: new VariationSource.Area(CoverageSource.Clouds.Default),
               frames: length.Map<VariationSource>(static end => new VariationSource.Time(end)).ToFin(Fault.Of(SkiaReason.Unfit, setting)),
               unlike: new VariationSource.Element())
           from next in varied.By.Exists(by => Mode(by) == mode && (mode != VaryBy.Place || by is VariationSource.Area { Source: CoverageSource.Ramp }))
               ? effect : varied.Driven(source)
           select next;

    internal static Seq<Row<Workspace>> Rows(Workspace workspace, PictureTool.Vary tool, Effect effect) {
        Option<EffectVariation> setting = EffectVariation.Of(effect, tool.Setting);
        VaryBy mode = setting.Bind(static varied => varied.By).Map(Mode).IfNone(VaryBy.Place);
        QuantityFormat format = RhinoQuantities.Of(workspace.Document);
        Option<AnimationSeries> series = workspace.Chosen.Bind(static entry => entry.Series).Filter(static take => take.Count > 1 && take.Rate is > 0d and < double.PositiveInfinity);
        Option<NodaTime.Duration> length = series.Map(static take => NodaTime.Duration.FromSeconds((take.Count - 1d) / take.Rate));
        Option<UnitsNet.Length> depth = workspace.Picture.Sample(workspace.View.Spot).Bind(static result => result.Distance);
        Seq<Property<Effect, float>> scatter = setting.Map(static varied => varied.Elements).IfNone([]);
        Option<string> range = from varied in setting
                               from ends in varied.Ends
                               let notation = varied.Setting.Measure(effect).IfNone(Scale.Free).Notation
                               select Wording.Write(format.Culture, "Vary.Range", ("low", format.Write(notation, double.Min(ends.First, ends.Second))),
                                   ("high", format.Write(notation, double.Max(ends.First, ends.Second))));
        Seq<Row<Workspace>> frames = (from take in series
                                      from keys in setting.Bind(static varied => varied.Keys)
                                      select EndpointRows(effect.Id, tool.Setting).Add(FrameTrack(tool.Setting, take.Count, take.Rate, keys))).IfNone([]);
        Option<string> Refusal(VaryBy choice) => (choice == VaryBy.Frames && length.IsNone, choice == VaryBy.Distance && !MaskTool.Available(workspace, PartBy.Distance)) switch {
            (true, _) => Some(Wording.Write(format.Culture, "Refusal.Vary.Single")),
            (_, true) => Some(Wording.Write(format.Culture, "Refusal.Vary.Depth")),
            _ => None,
        };
        return [
            CoverageControls.Title(nameof(PictureTool.Vary), string.Join(' ', effect.Kind.Name, setting.Map(static varied => varied.Setting.Name).IfNone(tool.Setting.Identifier)), range),
            .. toSeq(VaryBy.Items).Filter(choice => choice != VaryBy.Unlike || !scatter.IsEmpty)
                .Map(Row<Workspace> (choice) => {
                    Option<string> refusal = Refusal(choice);
                    return Row.Change<Workspace>(Wording.Write(format.Culture, choice.Caption),
                        state => refusal.Match(Some: static reason => Error.New(reason),
                            None: () => state.Edited(effect.Id, current => Switched(current, tool.Setting, choice, depth, length)))) with {
                        Emphasis = choice == mode ? Emphasis.Primary : Emphasis.Standard,
                        Help = refusal,
                    };
                }),
            .. mode == VaryBy.Unlike ? ScatterRows(effect.Id, scatter) : mode == VaryBy.Frames ? frames : [],
            Row.Change<Workspace>(Wording.Write(LocalText.Culture, "Vary.Swap"), state => state.Edited(effect.Id, current => Varied(current, tool.Setting).Bind(static varied => varied.Swapped()))) with {
                Shown = _ => range.IsSome && mode != VaryBy.Unlike && (mode != VaryBy.Frames || length.IsSome),
            },
            Row.Run<Workspace>(Wording.Write(LocalText.Culture, "Vary.One"), state => CoverageControls.Leaving(state, effect.Id, current => Varied(current, tool.Setting).Bind(static varied => varied.Flattened()))),
            CoverageControls.Done,
        ];
    }

    // --- [HANDLES]

    internal static Widget Drawn(WidgetState<Workspace> workspace, GradedFrame frame, Key setting, Effect effect)
        => EffectVariation.Of(effect, setting).Bind(static varied => varied.By).Bind(static by => by is VariationSource.Area area ? Some(area.Source) : None)
            .Map(source => source switch {
                CoverageSource.Ramp ramp => Ramp(workspace, frame.Camera.Sheet, effect, setting, ramp),
                CoverageSource.Distance range when MaskTool.Available(workspace.Value, PartBy.Distance) => CoverageControls.FloorLines(frame, workspace.Of(VaryingSource(
                    effect.Id, setting, new Key.Named(nameof(CoverageSource.Distance)), nameof(CoverageSource.Distance), CoverageControls.DistanceScale, range,
                    static (_, source) => Some((source.Near, source.Far)), static (current, _, pair) => CoverageControls.DistanceEnded(current, pair))),
                    (at, first) => Wording.Write(LocalText.Culture, "Vary.AtDistance", ("value",
                        EndText(workspace.Value, effect, setting, first)), ("distance", MaskTool.Distance(workspace.Value, at)))),
                CoverageSource.Light light => Lights(workspace, frame.Camera.Sheet, effect.Id, setting, light),
                CoverageSource.Clouds clouds => Patches(workspace, frame.Camera.Sheet, effect.Id, setting, clouds),
                CoverageSource.Shape or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Color or CoverageSource.Peaks or CoverageSource.Elevation or CoverageSource.Distance
                    or CoverageSource.Sky or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject => Widget.Empty,
            }).IfNone(Widget.Empty);

    private static Widget Ramp(WidgetState<Workspace> workspace, Rectangle3d sheet, Effect effect, Key setting, CoverageSource.Ramp initial) {
        Bound<UnitLine> line = workspace.Of(VaryingSource(effect.Id, setting, new Key.Named(nameof(CoverageSource.Ramp.Along)),
            Wording.Write(RhinoQuantities.Of(workspace.Document).Culture, "Vary.Place"), Scale.Free, initial,
            static (_, source) => Some(source.Along), static (layer, source, along) => layer with { Source = source with { Along = along } }));
        UnitLine place = line.Value.IfNone(initial.Along);
        bool firstStrong = EffectVariation.Of(effect, setting).Bind(static varied => varied.Ends).Exists(ends => double.Abs(ends.First) > double.Abs(ends.Second));
        return CoverageControls.RampAxis(sheet, line, place, firstStrong) + ViewEnds(workspace, sheet, effect.Id, setting, place);
    }

    private static Widget ViewEnds(WidgetState<Workspace> workspace, Rectangle3d sheet, Guid id, Key setting, UnitLine line)
        => Monoid.combine(Seq(line.From, line.To).Map((point, index) => {
            Bound<double> value = workspace.Of(Endpoint(id, setting, index));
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

    private static Seq<Row<Workspace>> ScatterRows(Guid id, Seq<Property<Effect, float>> fields)
        => fields.Map(Row<Workspace> (property) => new Field<Workspace, float>(property.Under<Workspace>(
            workspace => workspace.Stack.Find(id),
            (workspace, next) => workspace.Stack.Applied(new EffectEdit.Replace(next)).Map(stack => workspace with { Stack = stack }))));

    private static Seq<Row<Workspace>> EndpointRows(Guid id, Key setting)
        => Seq<Row<Workspace>>(new Field<Workspace, double>(Endpoint(id, setting, 0)), new Field<Workspace, double>(Endpoint(id, setting, 1)));

    private static Field<Workspace, int> FrameTrack(Key setting, int count, double rate, MotionCurve.Keys keys)
        => Row.Of(static (Workspace state) => state.View.Moment) with {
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
                    TrackHeight = Some(new StyleLength(23f)),
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength(168f)), Sizing.Content),
                };
            }),
        };

    private static Property<Workspace, double> Endpoint(Guid id, Key setting, int index)
        => Workspace.Control(id, setting.Under(new Key.Ordinal((uint)index)), index is 0 ? "A" : "B", Scale.Free,
            effect => EffectVariation.Of(effect, setting).Bind(static varied => varied.Ends).Map(pair => index is 0 ? pair.First : pair.Second),
            (effect, value) => from varied in Varied(effect, setting)
                               from prior in varied.Ends.ToFin(Fault.Of(SkiaReason.Unfit, setting))
                               from next in varied.WithEnds(index is 0 ? (value, prior.Second) : (prior.First, value))
                               select next) with {
            Domain = workspace => new Domain<double>.Measured(workspace.Stack.Find(id).Bind(effect => EffectVariation.Of(effect, setting)
                .Map(varied => varied.Setting.Measure(effect).IfNone(Scale.Free))).IfNone(Scale.Free)),
        };

    private static string EndText(Workspace workspace, Effect effect, Key setting, bool first)
        => (from varied in EffectVariation.Of(effect, setting)
            from ends in varied.Ends
            select RhinoQuantities.Of(workspace.Document).Write(varied.Setting.Measure(effect).IfNone(Scale.Free).Notation, first ? ends.First : ends.Second)).IfNone(setting.Identifier);

    private static Widget Lights(WidgetState<Workspace> workspace, Rectangle3d sheet, Guid id, Key setting, CoverageSource.Light initial)
        => CoverageControls.LightBar(sheet, Seq<(string Label, Func<LevelRange, float> Read)>(("A", static range => range.Low), ("B", static range => range.High))
            .Map((end, index) => workspace.Of(VaryingSource(id, setting, new Key.Ordinal((uint)index), end.Label, CoverageControls.LightStops, initial,
                (_, light) => Some(CoverageControls.StopsAt(end.Read(light.Levels))), (layer, light, stops) => CoverageControls.LightEnded(layer, light, index, stops)))));

    private static Widget Patches(WidgetState<Workspace> workspace, Rectangle3d sheet, Guid id, Key setting, CoverageSource.Clouds initial) {
        CultureInfo culture = RhinoQuantities.Of(workspace.Document).Culture;
        Bound<float> size = workspace.Of(VaryingSource(id, setting, new Key.Named(nameof(NoiseSource.ScaleX)),
            Wording.Write(culture, "Vary.PatchSize"), Scale.Percent.Within(0.01d, 1d), initial,
            static (_, clouds) => Some((float)clouds.Noise.ScaleX),
            static (layer, clouds, next) => Resized(clouds, next).Map(source => layer with { Source = source })));
        Bound<float> softness = workspace.Of(VaryingSource(id, setting, new Key.Named(nameof(Octaves.Roughness)),
            Wording.Write(culture, "Vary.Softness"), Scale.Percent, initial,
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

    private static Property<Workspace, TValue> VaryingSource<TSource, TValue>(
        Guid id, Key setting, Key control, string name, Scale scale, TSource initial,
        Func<CoverageLayer, TSource, Option<TValue>> read, Func<CoverageLayer, TSource, TValue, Fin<CoverageLayer>> write)
        where TSource : CoverageSource where TValue : notnull
        => Workspace.Control(id, control.Under(setting), name, scale,
            effect => ReadSource(EffectVariation.Of(effect, setting).Map(static varied => varied.Layers).IfNone([]), initial, read),
            (effect, value) => from varied in Varied(effect, setting)
                               from current in varied.Layers.Head.Bind(static layer => layer.Source is TSource source ? Some((Layer: layer, Source: source)) : None)
                                   .ToFin(Fault.Of(SkiaReason.Unfit, setting))
                               from next in write(current.Layer, current.Source, value)
                               from written in varied.WithLayers(next.Cons(varied.Layers.Skip(1)))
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
