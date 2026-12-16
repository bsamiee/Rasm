using System.Numerics;
using CommunityToolkit.HighPerformance;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PictureReading(Option<GradedFrame> Frame) {

    // --- [MEASUREMENTS]

    private static readonly Seq<string> s_planes = ["Red", "Green", "Blue", "Light"];

    public required Gamut Working { get; init; }
    public HashMap<Measurement, MeasuredValue> Measured { get; init; }
    public HashMap<Key, Transform> Sheets { get; init; }
    public Content<Rasm.UI.Media.ImageSource> Still { get; init; } = new Content<Rasm.UI.Media.ImageSource>.Pending();
    public Seq<double> Response { get; init; }
    public Option<ColorAxis> Legend { get; init; }

    private Measurement Mean => new Measurement.Luminance(FrameStatistic.MeanColor, Working);
    private Measurement Spread => new Measurement.Percentiles(0.01f, 0.99f, Some(Working));
    private static Measurement Clipping => new Measurement.Clipping(new LevelRange(0f, 1f));
    private Measurement Colors => new Measurement.Palette(5, None, Working);

    // --- [READINGS]

    public Option<Fraction> Brightness => Found<MeasuredValue.Statistic>(Mean).Map(mean => Fraction.Clamped(Vector3.Dot(Working.Luminance, mean.Value.AsVector3())));

    public Option<double> Contrast
        => Found<MeasuredValue.Levels>(Spread).Bind(static levels => levels switch {
            { Low: > 0f and var low, High: var high } => Some((double)float.Log2(high / low)),
            _ => None,
        });

    public Option<Fraction> Clipped
        => from clipped in Found<MeasuredValue.Clipped>(Clipping)
           from frame in Frame
           select Fraction.Clamped(clipped.Below.Zip(clipped.Above, static (below, above) => below + above).DefaultIfEmpty().Max() / ((float)frame.Extent.Width * frame.Extent.Height));

    public Option<Angle> Lit
        => Found<MeasuredValue.Palette>(Colors)
            .Bind(palette => toSeq(palette.Entries.OrderByDescending(entry => Vector3.Dot(Working.Luminance, entry.Color))).Head)
            .Map(brightest => new Unicolour(Working.Configuration, ColourSpace.RgbLinear, brightest.Color.X, brightest.Color.Y, brightest.Color.Z).Oklch)
            .Filter(static oklch => oklch.C >= 0.04d)
            .Map(static oklch => Angle.FromDegrees(oklch.H));

    public View Drawn(ScopeKind scope)
        => scope.Scoped(Working)
            .Bind(kind => Found<MeasuredValue.Counts>(new Measurement.Scope(kind)).ToFin(Fault.Of(UIReason.Missing, kind)))
            .Bind(static counts => counts.Planes
                .Map(static (plane, index) => Figured(plane).Map(figure => new Rasm.UI.Plotting.Series(s_planes.At(index).IfNone(nameof(Scope)), figure)))
                .Traverse(static series => series)
                .As())
            .Match(Succ: static series => (View)new Chart(series), Fail: static error => new View.Text(error.Message) { Role = TypeRole.Note });

    public Option<FrameSample> At(Spot spot)
        => Sheets.Find(spot.Region)
            .Map(sheet => sheet * new Point3d(spot.Share.X, spot.Share.Y, 0d))
            .Bind(static point => (Fraction.Validated((float)point.X), Fraction.Validated((float)point.Y)).Apply(static (across, down) => new UnitPoint(across, down)).As().ToOption())
            .Bind(At);

    public Option<FrameSample> At(UnitPoint point) => Frame.Bind(frame => frame.At(point));

    public Fin<IO<Unit>> Approach(RhinoDoc doc)
        => Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(Frame)))
            .Map(frame => Viewports.Edit(doc, new ViewportSet.One(new ViewportTarget.Active()), viewport =>
                    use(IO.lift(frame.Camera.Projection))
                        .Bind(projection => IO.lift(Fault.Unless(viewport.SetViewProjection(projection, updateTargetLocation: true), RhinoReason.Declined, viewport.Id)))
                        .Bracket(),
                new Redraw.AllViews())
                .Map(static _ => unit));

    private Option<TValue> Found<TValue>(Measurement asked) where TValue : MeasuredValue => Measured.Find(asked).Bind(static value => value is TValue held ? Some(held) : None);

    private Seq<Measurement> Asks(DarkroomView shown)
        => Seq(Mean, Spread, Clipping, Colors)
            + shown.Held<PictureTool.Stops>().Filter(static stops => stops.Levels).ToSeq().Bind(_ => shown.Scope.Scoped(Working).Map(static Measurement (kind) => new Measurement.Scope(kind)).ToSeq());

    // --- [SOURCES]

    public static StateReading<PictureReading> Of(RhinoDoc doc, StateSource<DarkroomView> view) {
        Atom<Option<(object Key, GradedFrame Frame, Option<ForkIO<Unit>> Following)>> held = Atom(Option<(object Key, GradedFrame Frame, Option<ForkIO<Unit>> Following)>.None);
        Atom<Option<((ImageFormation Formation, DisplayDevice Device, LegendChoice Range) Key, ColorAxis Legend, Seq<double> Response)>> formed =
            Atom(Option<((ImageFormation Formation, DisplayDevice Device, LegendChoice Range) Key, ColorAxis Legend, Seq<double> Response)>.None);
        Conduit<Unit, Unit> arrived = Conduit.make(Buffer<Unit>.Newest(1));
        StateSource<EffectChain> stacks = StackEffect.Of<DarkroomEffect>(doc);
        return new(
            from shown in view.Read.Map(static views => views.Head.IfNone(static () => new DarkroomView()))
            from stack in stacks.Read.Map(static read => read.Head.IfNone(EffectChain.Empty))
            from run in DarkroomEffect.Definition.Run(Some(doc), stack)
            let stops = shown.Held<PictureTool.Stops>()
            let formation = LegendChoice.Formation(stack)
            from wanted in shown.Entry.Match(
                Some: entry => KeptFrames.Written(entry, shown.Moment, KeptSize.Picture).Map(written => Some<object>((entry, shown.Moment, written))),
                None: static () => RenderSession.Latest(new Renderer.Current()).Map(static found => found.Map(static session => (object)session.Id)))
            from kept in held.ValueIO
            from frame in kept.Filter(prior => wanted.Exists(key => key.Equals(prior.Key))).Match(
                Some: static prior => IO.pure(Some(prior.Frame)),
                None: () =>
                    from opened in Opened(doc, run, shown, arrived)
                    from released in kept.Traverse(static prior => Released(prior.Following, prior.Frame)).As()
                    from swapped in held.SwapIO(_ => (wanted, opened).Apply(static (key, graded) => (Key: key, graded.Frame, graded.Following)).As())
                    select opened.Map(static graded => graded.Frame))
            let reading = new PictureReading(frame) { Working = run.Working }
            from pictured in frame.Traverse(graded => Pictured(graded, stack, reading.Asks(shown), shown.Loupe)).As()
            from sheets in IO.lift(() => frame.Map(graded => Sheeted(doc, graded.Camera.Sheet)).IfNone(HashMap<Key, Transform>()))
            from drawn in stops.Traverse(stopped => Formed(formed, (formation, formation.Shown(run.Display), new LegendChoice(stopped.Low, stopped.High)), run)).As()
            select reading with {
                Measured = pictured.Map(static picture => picture.Measured).IfNone(HashMap<Measurement, MeasuredValue>()),
                Sheets = sheets,
                Still = pictured.Map(static picture => picture.Still).IfNone(static () => new Content<Rasm.UI.Media.ImageSource>.Pending()),
                Response = drawn.Map(static formedRun => formedRun.Response).IfNone([]),
                Legend = drawn.Map(static formedRun => formedRun.Legend),
            },
            Source.merge(
                view.Changed, stacks.Changed, arrived.Source,
                RenderingEvent.Events.Of<RenderingEvent.Finished>().In(doc).Signal.Feed,
                Viewports.ProjectionChanged.In(doc).Signal.Feed));
    }

    private static IO<Option<(GradedFrame Frame, Option<ForkIO<Unit>> Following)>> Opened(RhinoDoc doc, StackRun run, DarkroomView shown, Conduit<Unit, Unit> arrived)
        => shown.Entry.Match(
            Some: chosen => KeptFrames.Find(doc, chosen, shown.Moment, KeptSize.Picture).Map(static found => found.Map(static graded => (Frame: graded, Following: Option<ForkIO<Unit>>.None))),
            None: () => RenderSession.Latest(new Renderer.Current()).Bind(found => found.Traverse(session =>
                from camera in new CameraSource.Rendered().Read(doc)
                from graded in GradedFrame.Open(run, session, camera)
                from following in session.Events.Of<RenderWindowEvent>().Within(_ => arrived.Post(unit), Delivery.Posted).Fork()
                select (Frame: graded, Following: Some(following))).As()));

    private static IO<Unit> Released(Option<ForkIO<Unit>> following, GradedFrame frame)
        => following.Traverse(static fork => fork.Cancel).As().Bind(_ => IO.lift(fun(frame.Dispose)));

    private static IO<(HashMap<Measurement, MeasuredValue> Measured, Content<Rasm.UI.Media.ImageSource> Still)> Pictured(GradedFrame graded, EffectChain stack, Seq<Measurement> asks, bool loupe)
        => use(graded.Run(stack, graded.Extent,
                asks.Map(static ask => new PixelPass.Measured(new PixelPass.Frame(), ask))), static ran => ran.Picture.Dispose())
            .Bind(ran => (loupe switch {
                true => IO.lift(() => MetalImages.Backed(ran.Picture, SKColorSpace.CreateSrgb()))
                    .Map(static Content<Rasm.UI.Media.ImageSource> (picture) => new Content<Rasm.UI.Media.ImageSource>.Ready(picture))
                    .Catch(static error => IO.pure<Content<Rasm.UI.Media.ImageSource>>(new Content<Rasm.UI.Media.ImageSource>.Failed(error))),
                false => IO.pure<Content<Rasm.UI.Media.ImageSource>>(new Content<Rasm.UI.Media.ImageSource>.Pending()),
            })
                .Map(still => (Measured: toHashMap(ran.Measured.Keys.Select(key => (key.Measurement, ran.Measured[key]))), Still: still)))
            .Bracket();

    private static IO<(ColorAxis Legend, Seq<double> Response)> Formed(
        Atom<Option<((ImageFormation Formation, DisplayDevice Device, LegendChoice Range) Key, ColorAxis Legend, Seq<double> Response)>> formed,
        (ImageFormation Formation, DisplayDevice Device, LegendChoice Range) key,
        StackRun run)
        => formed.ValueIO.Bind(kept => kept.Filter(prior => prior.Key.Equals(key)).Map(static prior => IO.pure((prior.Legend, prior.Response))).IfNone(() =>
            from ramp in key.Range.Ramp(key.Formation, run)
            from range in IO.lift(AxisRange.Validated(key.Range.Low, key.Range.High))
            let legend = new ColorAxis(new Axis.Linear(range), ramp)
            from response in (key.Range with { Samples = 64 }).Response(key.Formation, run)
            from swapped in formed.SwapIO(_ => Some((key, legend, response)))
            select (legend, response)));

    private static HashMap<Key, Transform> Sheeted(RhinoDoc doc, Rectangle3d sheet)
        => toHashMap(toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Choose(view => Homography(view.ActiveViewport, sheet).Map(xform => ((Key)new Key.Ordinal(view.RuntimeSerialNumber), xform))));

    private static Option<Transform> Homography(RhinoViewport viewport, Rectangle3d sheet) {
        Point3d corner = sheet.Plane.PointAt(sheet.X.T0, sheet.Y.T1);
        Transform screen = viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Screen) * new Transform {
            M00 = sheet.Plane.XAxis.X * sheet.X.Length, M01 = -sheet.Plane.YAxis.X * sheet.Y.Length, M03 = corner.X,
            M10 = sheet.Plane.XAxis.Y * sheet.X.Length, M11 = -sheet.Plane.YAxis.Y * sheet.Y.Length, M13 = corner.Y,
            M20 = sheet.Plane.XAxis.Z * sheet.X.Length, M21 = -sheet.Plane.YAxis.Z * sheet.Y.Length, M23 = corner.Z,
            M33 = 1d,
        };
        Transform planar = new() {
            M00 = screen.M00, M01 = screen.M01, M03 = screen.M03,
            M10 = screen.M10, M11 = screen.M11, M13 = screen.M13,
            M22 = 1d,
            M30 = screen.M30, M31 = screen.M31, M33 = screen.M33,
        };
        return planar.TryGetInverse(out Transform shared)
            ? Some(shared * new Transform { M00 = viewport.Size.Width, M11 = viewport.Size.Height, M22 = 1d, M33 = 1d })
            : None;
    }

    private static Fin<Figure> Figured(ReadOnlyMemory2D<float> plane)
        => plane.Height switch {
            1 => new Figure.Curve(new Samples(Flat(plane))),
            _ => Figure.Field.Validated(plane.Width, plane.Height, new Samples(Flat(plane))).Map(static Figure (field) => field),
        };

    private static ReadOnlyMemory<float> Flat(ReadOnlyMemory2D<float> plane) => plane.TryGetMemory(out ReadOnlyMemory<float> flat) ? flat : plane.ToArray().Cast<float>().ToArray();
}
