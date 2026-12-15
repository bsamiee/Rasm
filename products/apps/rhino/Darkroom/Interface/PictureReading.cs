using System.Numerics;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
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
using Wacton.Unicolour;
using ImageSource = Rasm.UI.Media.ImageSource;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PictureReading(Option<GradedFrame> Frame) {

    // --- [MEASUREMENTS]

    private static readonly Seq<string> s_planes = ["Red", "Green", "Blue", "Light"];
    private static readonly Fin<PixelExtent> s_response = PixelExtent.Validated(64, 1);

    public required Gamut Working { get; init; }
    public HashMap<Measurement, MeasuredValue> Measured { get; init; }
    public HashMap<Key, Transform> Sheets { get; init; }
    public Content<ImageSource> Still { get; init; } = new Content<ImageSource>.Pending();
    public Seq<double> Response { get; init; }

    private Measurement Mean => new Measurement.Luminance(FrameStatistic.MeanColor, Working);
    private Measurement Spread => new Measurement.Percentiles(0.01f, 0.99f, Some(Working));
    private Measurement Clipping => new Measurement.Clipping(new LevelRange(0f, 1f));
    private Measurement Colors => new Measurement.Palette(5, None, Working);

    // --- [READINGS]

    public Option<Fraction> Brightness
        => Measured.Find(Mean).Bind(static value => value switch {
            MeasuredValue.Statistic { Value: var mean } => Some(mean),
            MeasuredValue.Levels or MeasuredValue.Stops or MeasuredValue.Counts or MeasuredValue.Clipped or MeasuredValue.Palette or MeasuredValue.Lighting or MeasuredValue.Patches or MeasuredValue.Comparison or MeasuredValue.Cct => None,
        }).Map(mean => Fraction.Clamped(Vector3.Dot(Working.Luminance, mean.AsVector3())));

    public Option<double> Contrast
        => Measured.Find(Spread).Bind(static value => value switch {
            MeasuredValue.Levels { Low: > 0f and var low, High: var high } => Some((double)float.Log2(high / low)),
            MeasuredValue.Levels or MeasuredValue.Statistic or MeasuredValue.Stops or MeasuredValue.Counts or MeasuredValue.Clipped or MeasuredValue.Palette or MeasuredValue.Lighting or MeasuredValue.Patches or MeasuredValue.Comparison or MeasuredValue.Cct => None,
        });

    public Option<int> Clipped
        => Measured.Find(Clipping).Bind(static value => value switch {
            MeasuredValue.Clipped { Below: var below, Above: var above } => toSeq(below).Zip(toSeq(above)).Map(static pair => pair.First + pair.Second).Max(0) switch {
                0 => None,
                var most => Some(most),
            },
            MeasuredValue.Statistic or MeasuredValue.Levels or MeasuredValue.Stops or MeasuredValue.Counts or MeasuredValue.Palette or MeasuredValue.Lighting or MeasuredValue.Patches or MeasuredValue.Comparison or MeasuredValue.Cct => None,
        });

    public Option<Hue> Lit
        => Measured.Find(Colors).Bind(static value => value switch {
            MeasuredValue.Palette { Entries: var entries } => Some(entries),
            MeasuredValue.Statistic or MeasuredValue.Levels or MeasuredValue.Stops or MeasuredValue.Counts or MeasuredValue.Clipped or MeasuredValue.Lighting or MeasuredValue.Patches or MeasuredValue.Comparison or MeasuredValue.Cct => None,
        })
        .Bind(entries => toSeq(entries.OrderByDescending(entry => Vector3.Dot(Working.Luminance, entry.Color))).Head)
        .Map(brightest => new Unicolour(Working.Configuration, ColourSpace.RgbLinear, brightest.Color.X, brightest.Color.Y, brightest.Color.Z).Oklch)
        .Filter(static oklch => oklch.C >= 0.04d)
        .Map(static oklch => new Hue(oklch.H));

    public Fin<ColorAxis> Legend(PictureTool.Stops stops)
        => AxisRange.Validated(stops.Low, stops.High).Map(range => new ColorAxis(new Axis.Linear(range), ExposureLegend.Ramp(stops.Low, stops.High)));

    public View Drawn(ScopeKind scope)
        => scope.Scoped(Working)
            .Bind(kind => Measured.Find(new Measurement.Scope(kind)).ToFin(Fault.Of(UIReason.Missing, kind)))
            .Bind(static value => value switch {
                MeasuredValue.Counts { Planes: var planes } => Fin.Succ(planes),
                MeasuredValue.Statistic or MeasuredValue.Levels or MeasuredValue.Stops or MeasuredValue.Clipped or MeasuredValue.Palette or MeasuredValue.Lighting or MeasuredValue.Patches or MeasuredValue.Comparison or MeasuredValue.Cct => Fault.Of(UIReason.Missing, value),
            })
            .Match(
                Succ: planes => new Chart(planes.Map(static (plane, index) => new Series(s_planes.At(index).IfNone(nameof(Scope)), plane.Height switch {
                    1 => new Figure.Curve(new Samples(Flat(plane))),
                    _ => (Figure)new Figure.Field(plane.Width, plane.Height, new Samples(Flat(plane))),
                }))),
                Fail: static error => (View)new View.Text(error.Message) { Role = TypeRole.Note });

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

    private Seq<Measurement> Asks(DarkroomView shown)
        => Seq(Mean, Spread, Clipping, Colors)
            + Levelled(shown) switch {
                true => shown.Scope.Scoped(Working).Map(static kind => (Measurement)new Measurement.Scope(kind)).ToSeq(),
                false => [],
            };

    private static bool Levelled(DarkroomView shown) => shown.Tool.Exists(static tool => tool is PictureTool.Stops { Levels: true });

    // --- [SOURCES]

    public static StateSource<PictureReading> Of(RhinoDoc doc, StateSource<DarkroomView> view) {
        Atom<Option<(object Key, GradedFrame Frame, ForkIO<Unit> Following)>> held = Atom(Option<(object Key, GradedFrame Frame, ForkIO<Unit> Following)>.None);
        Atom<HashMap<Measurement, MeasuredValue>> measured = Atom(HashMap<Measurement, MeasuredValue>());
        Conduit<Unit, Unit> arrived = Conduit.make(Buffer<Unit>.Newest(1));
        StateSource<EffectChain> stacks = DarkroomEffect.Of(doc);
        return new(
            from shown in view.Read.Map(static views => views.Head.IfNone(static () => new DarkroomView()))
            from stack in stacks.Read.Map(static read => read.Head.IfNone(EffectChain.Empty))
            from run in DarkroomEffect.Definition.Run(Some(doc), stack)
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
                            new CameraSource.Rendered().Read(doc).Bind(camera => GradedFrame.Open(run, session.Frame, camera))).As()))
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
                (true, { IsSome: true } graded) => graded.Traverse(picture => IO.lift(() => new SkiaSharp.SKSizeI(picture.Extent.Width, picture.Extent.Height))
                        .Bind(size => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(extent => picture.Run(stack, extent)).Bind(texture => RenderPicture.Read(texture, size))))
                    .As()
                    .Map(static image => image.Match(Some: static picture => (Content<ImageSource>)new Content<ImageSource>.Ready(new ImageSource.Still(picture)), None: static () => new Content<ImageSource>.Pending()))
                    .Catch(static _ => true, static error => IO.pure<Content<ImageSource>>(new Content<ImageSource>.Failed(error))),
                _ => IO.pure<Content<ImageSource>>(new Content<ImageSource>.Pending()),
            }
            from response in Levelled(shown) switch {
                true => Responded(run, stack, shown.Tool.Bind(static tool => tool switch {
                    PictureTool.Stops stops => Some(stops),
                    PictureTool.Light or PictureTool.Strip or PictureTool.Compare or PictureTool.Frame => None,
                }).IfNone(static () => new PictureTool.Stops())),
                false => IO.pure(Seq<double>()),
            }
            select reading with { Measured = values, Sheets = sheets, Still = still, Response = response },
            Source.merge(
                view.Changed, stacks.Changed, arrived.Source,
                RenderingEvent.Events.Of<RenderingEvent.Finished>().In(doc).Signal.Source,
                Viewports.ProjectionChanged.In(doc).Signal.Source),
            static _ => unitIO);
    }

    private static IO<Seq<double>> Responded(StackRun run, EffectChain stack, PictureTool.Stops stops)
        => from formation in IO.lift(stack.Effects.Choose(static effect => effect is Effect<ImageFormation> held ? Some(held.State) : None).Head
               .IfNone(ImageFormation.Default)
               .View.Transform(run.Working, run.Display))
           from extent in IO.lift(s_response)
           from rendered in PassEncoder.Rendered(formation.Legend(new ColorEncoding(run.Working, new Transfer.Linear()), stops.Low, stops.High, extent), new FramePixels(extent))
           select toSeq(rendered.View.Span.GetRowSpan(0).ToArray()).Map(texel => (double)Vector3.Dot(run.Working.Luminance, texel.AsVector3())).Strict();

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

    private static ReadOnlyMemory<float> Flat(CommunityToolkit.HighPerformance.ReadOnlyMemory2D<float> plane) {
        float[] copied = GC.AllocateUninitializedArray<float>(checked((int)plane.Length));
        plane.Span.CopyTo(copied);
        return copied;
    }
}
