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
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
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
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PictureReading(Option<GradedFrame> Frame) {

    // --- [MEASUREMENTS]

    private static readonly Seq<string> s_planes = ["Red", "Green", "Blue", "Light"];
    private const int ResponseSamples = 64;

    public required Gamut Working { get; init; }
    public HashMap<Measurement, MeasuredValue> Measured { get; init; }
    public HashMap<Key, Transform> Sheets { get; init; }
    public Content<Rasm.UI.Media.ImageSource> Still { get; init; } = new Content<Rasm.UI.Media.ImageSource>.Pending();
    public Seq<double> Response { get; init; }
    public Option<ColorAxis> Legend { get; init; }

    private Measurement Mean => new Measurement.Luminance(FrameStatistic.MeanColor, Working);
    private Measurement Spread => new Measurement.Percentiles(0.01f, 0.99f, Some(Working));
    private Measurement Clipping => new Measurement.Clipping(new LevelRange(0f, 1f));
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

    public Option<Hue> Lit
        => Found<MeasuredValue.Palette>(Colors)
            .Bind(palette => toSeq(palette.Entries.OrderByDescending(entry => Vector3.Dot(Working.Luminance, entry.Color))).Head)
            .Map(brightest => new Unicolour(Working.Configuration, ColourSpace.RgbLinear, brightest.Color.X, brightest.Color.Y, brightest.Color.Z).Oklch)
            .Filter(static oklch => oklch.C >= 0.04d)
            .Map(static oklch => new Hue(oklch.H));

    public View Drawn(ScopeKind scope)
        => scope.Scoped(Working)
            .Bind(kind => Found<MeasuredValue.Counts>(new Measurement.Scope(kind)).ToFin(Fault.Of(UIReason.Missing, kind)))
            .Bind(static counts => counts.Planes
                .Map(static (plane, index) => Figured(plane).Map(figure => new Series(s_planes.At(index).IfNone(nameof(Scope)), figure)))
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
        Atom<Option<(object Key, GradedFrame Frame, ForkIO<Unit> Following)>> held = Atom(Option<(object Key, GradedFrame Frame, ForkIO<Unit> Following)>.None);
        Atom<HashMap<Measurement, MeasuredValue>> measured = Atom(HashMap<Measurement, MeasuredValue>());
        Atom<Option<((ImageFormation Formation, DisplayDevice Device, LegendChoice Range) Key, ColorAxis Legend, Seq<double> Response)>> formed =
            Atom(Option<((ImageFormation Formation, DisplayDevice Device, LegendChoice Range) Key, ColorAxis Legend, Seq<double> Response)>.None);
        Conduit<Unit, Unit> arrived = Conduit.make(Buffer<Unit>.Newest(1));
        StateSource<EffectChain> stacks = DarkroomEffect.Of(doc);
        return new(
            from shown in view.Read.Map(static views => views.Head.IfNone(static () => new DarkroomView()))
            from stack in stacks.Read.Map(static read => read.Head.IfNone(EffectChain.Empty))
            from run in DarkroomEffect.Definition.Run(Some(doc), stack)
            let stops = shown.Held<PictureTool.Stops>()
            let formation = LegendChoice.Formation(stack)
            from wanted in shown.Entry.Match(
                Some: entry => IO.pure(Some<object>(entry)),
                None: static () => RenderSession.Latest(new Renderer.Current()).Map(static found => found.Map(static session => (object)session.Id)))
            from kept in held.ValueIO
            from frame in kept.Filter(prior => wanted.Exists(key => key.Equals(prior.Key))).Match(
                Some: static prior => IO.pure(Some(prior.Frame)),
                None: () =>
                    from opened in shown.Entry.Match(
                        Some: entry => KeptFrames.Find(doc, entry),
                        None: () => RenderSession.Latest(new Renderer.Current()).Bind(found => found.Traverse(session =>
                            new CameraSource.Rendered().Read(doc).Bind(camera => GradedFrame.Open(run, session, camera))).As()))
                    from following in opened.Traverse(graded => graded.Measured.ReduceIO(unit, (_, values) =>
                        measured.SwapIO(_ => values).Bind(_ => arrived.Post(unit)).Map(static _ => Reduced.Continue(unit))).Fork()).As()
                    from released in kept.Traverse(static prior => prior.Following.Cancel.Bind(_ => IO.lift(fun(prior.Frame.Dispose)))).As()
                    from swapped in held.SwapIO(_ => (wanted, opened, following).Apply(static (key, graded, fork) => (Key: key, Frame: graded, Following: fork)))
                    select opened)
            let reading = new PictureReading(frame) { Working = run.Working }
            from asked in frame.Traverse(graded => graded.Asked.SwapIO(_ => reading.Asks(shown))).As()
            from values in measured.ValueIO
            from sheets in IO.lift(() => frame.Map(graded => Sheeted(doc, graded.Camera.Sheet)).IfNone(HashMap<Key, Transform>()))
            from still in (shown.Loupe, frame) switch {
                (true, { IsSome: true } graded) => graded.Traverse(picture => use(picture.Run(stack, picture.Extent)).Bind(texture => RenderPicture.Read(texture.Texture, new SKSizeI(picture.Extent.Width, picture.Extent.Height))).Bracket())
                    .As()
                    .Map(static image => image.Match(Some: static picture => (Content<Rasm.UI.Media.ImageSource>)new Content<Rasm.UI.Media.ImageSource>.Ready(new Rasm.UI.Media.ImageSource.Still(picture)), None: static () => new Content<Rasm.UI.Media.ImageSource>.Pending()))
                    .Catch(static _ => true, static error => IO.pure<Content<Rasm.UI.Media.ImageSource>>(new Content<Rasm.UI.Media.ImageSource>.Failed(error))),
                _ => IO.pure<Content<Rasm.UI.Media.ImageSource>>(new Content<Rasm.UI.Media.ImageSource>.Pending()),
            }
            from drawn in stops.Traverse(held => Formed(formed, (formation, formation.Shown(run.Display), new LegendChoice(held.Low, held.High)), run)).As()
            select reading with {
                Measured = values,
                Sheets = sheets,
                Still = still,
                Response = drawn.Map(static held => held.Response).IfNone([]),
                Legend = drawn.Map(static held => held.Legend),
            },
            Source.merge(
                view.Changed, stacks.Changed, arrived.Source,
                RenderingEvent.Events.Of<RenderingEvent.Finished>().In(doc).Signal.Source,
                Viewports.ProjectionChanged.In(doc).Signal.Source));
    }

    private static IO<(ColorAxis Legend, Seq<double> Response)> Formed(
        Atom<Option<((ImageFormation Formation, DisplayDevice Device, LegendChoice Range) Key, ColorAxis Legend, Seq<double> Response)>> formed,
        (ImageFormation Formation, DisplayDevice Device, LegendChoice Range) key,
        StackRun run)
        => formed.ValueIO.Bind(kept => kept.Filter(prior => prior.Key.Equals(key)).Map(static prior => IO.pure((prior.Legend, prior.Response))).IfNone(() =>
            from ramp in key.Range.Ramp(key.Formation, run)
            from range in IO.lift(AxisRange.Validated(key.Range.Low, key.Range.High))
            let legend = new ColorAxis(new Axis.Linear(range), ramp)
            from response in (key.Range with { Samples = ResponseSamples }).Response(key.Formation, run)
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
