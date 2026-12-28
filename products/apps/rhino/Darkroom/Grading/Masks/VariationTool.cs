using System.Globalization;
using Darkroom.Pictures;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets.Styling;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Darkroom.Grading.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class VariationTool {
    private static readonly Sizing s_track = new Sizing.Fixed(new StyleLength(168f));

    internal static Fin<IO<Unit>> Open(Workspace workspace, Effect effect, Key setting)
        => Varied(effect, setting)
            .Bind(varied => varied.Axis.IsNone ? varied.Along(Some<VariationAxis>(new VariationAxis.Place(CoverageControls.DefaultRamp))) : effect)
            .Map(next => when(next != effect, workspace.Apply(new EffectEdit.Replace(next))).As()
                >> workspace.Write(live => live.Tooled(Some<PictureTool>(new PictureTool.Vary(effect.Id, setting)))));

    private static Fin<EffectVariation> Varied(Effect effect, Key setting) => EffectVariation.Of(effect, setting).ToFin(Fault.Of(FinishingReason.Missing, setting));

    private static Property<Workspace, T> Held<T>(Guid effect, Property<Effect, T> property) where T : notnull
        => property.Under<Workspace>(state => state.Stack.Find(effect), static (state, next) => state.Edited(next.Id, _ => next))
            with { Key = property.Key.Under(PanelInterface.KeyOf(effect)) };

    // --- [ROWS]

    internal static Seq<Row<Workspace>> Rows(Workspace workspace, PictureTool.Vary tool, Effect effect) {
        QuantityFormat format = RhinoQuantities.Of(workspace.Document);
        CultureInfo culture = format.Culture;
        return [.. EffectVariation.Of(effect, tool.Setting).Map(Offered).IfNone([]), Overlays.Done(culture)];

        Seq<Row<Workspace>> Offered(EffectVariation varied) {
            Option<AnimationSeries> series = workspace.Chosen.Bind(static entry => entry.Series).Filter(static take => take.Count > 1 && take.Rate is > 0d and < double.PositiveInfinity);
            Option<UnitsNet.Length> depth = workspace.Picture.Sample(workspace.View.Spot).Bind(static result => result.Distance).Filter(static at => at > UnitsNet.Length.FromMeters(2d));
            Notation notation = varied.Setting.Measure(effect).IfNone(Scale.Free).Notation;
            Seq<(string Caption, Option<VariationAxis> Axis, Option<string> Refusal)> choices = [
                ("Vary.Place", new VariationAxis.Place(CoverageControls.DefaultRamp), None),
                ("Pill.Distance", new VariationAxis.Place(depth.Map(static at => new CoverageSource.Distance(at / 2d, at * 1.5d)).IfNone(CoverageSource.Distance.Default)),
                    workspace.Picture.Frame.Exists(static frame => frame.DepthRange.IsSome) ? None : Some("Refusal.Vary.Depth")),
                ("Pill.Light", new VariationAxis.Place(CoverageSource.Light.Default with { Levels = new LevelRange(Metering.Light(-2d), Metering.Light(2d)), LuminanceRamp = true }), None),
                ("Vary.Patches", new VariationAxis.Place(CoverageSource.Clouds.Default), None),
                ("Vary.Frames", varied.Over(series.Map(static take => NodaTime.Duration.FromSeconds((take.Count - 1d) / take.Rate)).IfNone(NodaTime.Duration.Zero))
                    .Map<VariationAxis>(static curve => new VariationAxis.Time(curve)), series.IsSome ? None : Some("Refusal.Vary.Single")),
                ("Vary.Unlike", varied.Elements.IsEmpty ? None : Some<VariationAxis>(new VariationAxis.Element()), None),
            ];
            return [
                Overlays.Said($"{effect.Kind.Name} {varied.Setting.Name}", varied.Ends.Map(ends => Wording.Write(culture, "Vary.Range",
                    ("low", format.Write(notation, double.Min(ends.First, ends.Second))), ("high", format.Write(notation, double.Max(ends.First, ends.Second)))))),
                .. choices.Choose(choice => choice.Axis.Map(axis => Choice(choice.Caption, axis, choice.Refusal.Map(key => Wording.Write(culture, key))))),
                .. varied.Axis.ToSeq().Bind(axis => axis switch {
                    VariationAxis.Place => Swapping(),
                    VariationAxis.Time { Curve: var curve } => series.ToSeq().Bind(take => Timed(take, curve)),
                    VariationAxis.Element => varied.Elements.Map(Row<Workspace> (field) => Row.Of(Held(effect.Id, field))),
                }),
                Row.Change<Workspace>(Wording.Write(culture, "Vary.One"), state => Changed(state, static held => held.Along(None)).Map(static next => next.Tooled(None))),
            ];

            Row<Workspace> Choice(string caption, VariationAxis axis, Option<string> refusal) {
                bool current = varied.Axis.Exists(axis.Alike);
                return (Row.Change<Workspace>(Wording.Write(culture, caption), state => refusal.Match<Fin<Workspace>>(
                    Some: static reason => Error.New(reason),
                    None: () => current ? state : Changed(state, held => held.Along(Some(axis))))) with { Help = refusal }).Chosen(current);
            }

            Seq<Row<Workspace>> Swapping()
                => varied.Ends.IsSome ? [Row.Change<Workspace>(Wording.Write(culture, "Vary.Swap"), state => Changed(state, static held => held.Swapped()))] : [];

            Seq<Row<Workspace>> Timed(AnimationSeries take, MotionCurve curve)
                => curve is MotionCurve.Keys keys ? [
                    Row.Of(Held(effect.Id, EffectVariation.EndsOf(varied.Setting))).Drawn(static bound => new Slider<(double First, double Second)>(bound) { Ends = true, Width = s_track }),
                    Track(take, keys),
                    .. Swapping(),
                ] : [];

            Fin<Workspace> Changed(Workspace state, Func<EffectVariation, Fin<Effect>> change) => state.Edited(effect.Id, held => Varied(held, tool.Setting).Bind(change));
        }

        Field<Workspace, int> Track(AnimationSeries take, MotionCurve.Keys keys)
            => Row.Of(static (Workspace state) => state.View.Moment).Drawn(bound => {
                SequenceDomain.Sampled domain = SequenceDomain.Sampled.Validated(take.Count, rate: take.Rate).ThrowIfFail();
                SequenceCoordinates<int> frames = domain.Indices<int>();
                return new Timeline<(int Frame, int Ordinal)>(new Key.Named(nameof(VariationAxis.Time)).Under(tool.Setting), bound.Name, domain.Track().ThrowIfFail(),
                    keys.Points.Map((point, index) => ((int)domain.IndexAt(point.Time), index)), static mark => new Key.Ordinal((uint)mark.Ordinal),
                    mark => frames.PointAt(mark.Frame, StyleRole.Mark)) {
                    Domain = Some<SequenceDomain>(domain),
                    Playhead = frames.Playhead(bound),
                    TrackHeight = Some(new StyleLength(23f)),
                    Width = s_track,
                };
            });
    }

    // --- [HANDLES]

    internal static Widget Drawn(WidgetState<Workspace> workspace, GradedFrame frame, Key setting, Effect effect) {
        QuantityFormat format = RhinoQuantities.Of(workspace.Document);
        return (from varied in EffectVariation.Of(effect, setting).Filter(static held => held.Axis.Exists(static axis => axis is VariationAxis.Place))
                from held in varied.Ends
                from layer in workspace.Under(setting.Under(PanelInterface.KeyOf(effect.Id)),
                    state => state.Stack.Find(effect.Id).Bind(found => EffectVariation.Of(found, setting)).Bind(static found => found.Layers.Head),
                    (state, next) => state.Edited(effect.Id, current => Varied(current, setting).Bind(found => found.WithLayers(next.Cons(found.Layers.Skip(1))))))
                let ends = workspace.Of(Held(effect.Id, EffectVariation.EndsOf(varied.Setting)))
                let scale = ends.Domain.Measure.IfNone(Scale.Free)
                select CoverageControls.In(format.Culture).Drawn(layer, frame,
                    (at, first) => Wording.Write(format.Culture, "Vary.AtDistance", ("value", format.Write(scale.Notation, first ? held.First : held.Second)), ("distance", at)),
                    (at, first) => End(ends, scale, at, first))).IfNone(Widget.Empty);

        Widget End(Bound<(double First, double Second)> ends, Scale scale, UnitPoint at, bool first) {
            Bound<double> value = ends.Focused(pair => Some(first ? pair.First : pair.Second), (pair, to) => first ? (to, pair.Second) : (pair.First, to),
                Some<Domain<double>>(new Domain<double>.Measured(scale))) with { Key = new Key.Ordinal(first ? 0u : 1u).Under(ends.Key) };
            Plane plane = frame.Camera.Sheet.Plane with { Origin = frame.Camera.Sheet.PointAt(at) };
            Readout field = Readout.Field(value, scale.Notation);
            return new WidgetPart(new Primitive.Label(field, new ScalarPoint(0d, 15d, 0d)) { Places = LabelPlace.Beside }) {
                Role = WidgetRole.Label,
                Frame = new PartFrame.Sized(plane),
                Readout = Some(field),
                Step = value,
                Input = new PartInput.Hold(new Drag(new PartMotion.Translate(value, new Plane(plane.Origin, plane.XAxis), Axes.Z))),
            };
        }
    }
}
