using System.Drawing;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport.Depth;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Viewport.Output;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Recording(IO<(int Frames, NodaTime.Duration Elapsed)> Progress);

public closed record PictureSource {
    public sealed record Printed(PageSource Source) : PictureSource;

    public sealed record Screen(ViewportSet Set, ViewCapture Capture) : PictureSource;

    public sealed record Mode(ViewportSet Set, Guid Id, Option<Size> Pixels = default) : PictureSource {
        public Seq<Step<DisplayPipelineAttributes>> Steps { get; init; }
    }

    public sealed record Posed(ViewportTarget Viewport, Seq<CameraPose> Poses, Option<Size> Pixels = default) : PictureSource;

    public sealed record Depth(DepthSource Source) : PictureSource;

    public sealed record Made(Seq<IO<Bitmap>> Pictures) : PictureSource;

    internal IO<Seq<IO<(Bitmap Bitmap, Option<double> Density)>>> Shots(RhinoDoc doc)
        => this switch {
            Printed { Source: var source } => source.Pages(doc).Map(static pages => pages.Map(static page =>
                use(page.Settings).Bind(static settings => Captured(Products.Of(() => ViewCapture.CaptureToBitmap(settings)), Some(settings.Resolution))))),
            Screen { Set: var set, Capture: var capture } => Views(doc, set, view => Products.Of(() => capture.CaptureToBitmap(view))),
            Mode { Set: var set, Id: var id, Pixels: var pixels, Steps: var steps } =>
                from description in use(Products.Of(() => DisplayModeDescription.GetDisplayMode(id)).OnMainThread)
                from edited in EditStage.InPlace<DisplayPipelineAttributes>().Apply(description.DisplayAttributes, steps)
                from views in Views(doc, set, view => Products.Of(() => view.CaptureToBitmap(pixels.IfNone(() => view.ActiveViewport.Size), edited)))
                select views,
            Posed { Viewport: var viewport, Poses: var poses, Pixels: var pixels } => new CameraSource.Port(viewport).Read(doc).Map(view => poses.Map(pose =>
                Captured((view with { Pose = pose }).Within(doc, viewport, Viewports.With(doc, viewport, row =>
                    Products.Of(() => row.View.CaptureToBitmap(pixels.IfNone(() => row.Viewport.Size)))))))),
            Depth { Source: var source } => IO.pure(Seq(Captured(DepthReading.Read(doc, source, static reading => reading.Grayscale)))),
            Made { Pictures: var pictures } => IO.pure(pictures.Map(static picture => Captured(picture))),
        };

    private static IO<(Bitmap Bitmap, Option<double> Density)> Captured(IO<Bitmap> capture, Option<double> density = default)
        => use(capture).Map(bitmap => (Bitmap: bitmap, Density: density));

    private static IO<Seq<IO<(Bitmap Bitmap, Option<double> Density)>>> Views(RhinoDoc doc, ViewportSet set, Func<RhinoView, IO<Bitmap>> capture)
        => Viewports.Resolve(doc, set).Map(rows => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber)).Map(view => Captured(capture(view))).Strict());
}

public closed record VideoSource {
    public sealed record View(ViewportTarget Viewport, Func<Recording, IO<Unit>> During, Option<Rectangle> Region = default) : VideoSource;

    public sealed record Screen(Rectangle Region, Func<Recording, IO<Unit>> During) : VideoSource;

    public sealed record Drawn(ViewportTarget Viewport, Func<Recording, IO<Unit>> During) : VideoSource;

    public sealed record Pictures(IterableNE<PictureSource> Sources) : VideoSource;

    // --- [RECORDING]

    internal IO<Unit> Recorded(RhinoDoc doc, FilePath staged, VideoSettings settings)
        => this switch {
            View { Viewport: var viewport, During: var during, Region: var region } => Viewports.With(doc, viewport, row =>
                Watched(() => (ViewRecorder.Start(row.View, region.IfNone(Rectangle.Empty), staged.To(), settings, out string message), message), during)),
            Screen { Region: var region, During: var during } =>
                Watched(() => (ViewRecorder.StartScreenRegion(region, staged.To(), settings, out string message), message), during),
            Drawn { Viewport: var viewport, During: var during } => Viewports.With(doc, viewport, row => Framed(row, staged, settings, during)),
            Pictures { Sources: var sources } => Written(doc, staged, settings, sources),
        };

    private static IO<Unit> Watched(Func<(ViewRecorder? Product, string Message)> start, Func<Recording, IO<Unit>> during)
        => (from recorder in Opened(start)
            from ran in during(new Recording(IO.lift(() => (recorder.FrameCount, recorder.Duration.ToDuration()))))
            from stopped in IO.lift(() => recorder.Stop() ? Fin.Succ(unit) : Fin.Fail<Unit>(Refused(nameof(ViewRecorder), recorder.ErrorMessage))).OnMainThread
            select unit).Bracket();

    private static IO<Unit> Framed(ViewportRef row, FilePath staged, VideoSettings settings, Func<Recording, IO<Unit>> during)
        => (from size in IO.lift(() => row.View.DisplayPipeline.FrameSize)
            from writer in Opened(() => (VideoWriter.Create(staged.To(), size.Width, size.Height, settings, out string message), message))
            from refused in IO.lift(static () => Atom(Seq<Error>()))
            from ran in new Conduit(new ConduitChannel.Pixels((viewport, frame) => Added(writer, refused, viewport.Id == row.Viewport.Id, frame)))
                .Enable(new Redraw.View(row.View))
                .Bind(_ => during(new Recording(IO.lift(() => writer.FrameCount).Map(frames => (frames, settings.FramesPerSecond switch {
                    > 0 and var rate => NodaTime.Duration.FromSeconds((double)frames / rate),
                    _ => NodaTime.Duration.Zero,
                })))))
                .Bracket()
            from refusals in IO.lift(() => refused.Value)
            from finished in Finished(writer, refusals)
            select unit).Bracket();

    private static IO<Unit> Written(RhinoDoc doc, FilePath staged, VideoSettings settings, IterableNE<PictureSource> sources)
        => (from shots in toSeq(sources).MapM(source => source.Shots(doc)).Map(static rows => rows.Flatten())
            from first in IO.lift(() => Conversions.Required(shots.Head, subject: nameof(Pictures)))
            from opening in first
            let size = settings is { Width: > 0, Height: > 0 } ? new Size(settings.Width, settings.Height) : opening.Bitmap.Size
            from writer in Opened(() => (VideoWriter.Create(staged.To(), size.Width, size.Height, settings, out string message), message))
            from added in Appended(writer, opening.Bitmap)
            from rest in shots.Tail.MapM(shot => shot.Bind(picture => Appended(writer, picture.Bitmap)).Bracket())
            from finished in Finished(writer, [])
            select unit).Bracket();

    // --- [WRITERS]

    private static IO<T> Opened<T>(Func<(T? Product, string Message)> open) where T : class, IDisposable
        => use(IO.lift(() => open() switch {
            ( { } product, _) => Fin.Succ(product),
            (_, var message) => Fin.Fail<T>(Refused(typeof(T).Name, message)),
        }).OnMainThread, static product => IO.lift(product.Dispose).OnMainThread);

    private static Unit Added(VideoWriter writer, Atom<Seq<Error>> refused, bool shown, PixelView frame)
        => (shown, frame.Size == new Size(writer.Width, writer.Height)) switch {
            (false, _) => unit,
            (true, false) => ignore(refused.Swap(held => held.Add(Fault.Of(RhinoReason.Mismatched, (Frame: frame.Size, Video: new Size(writer.Width, writer.Height)))))),
            (true, true) => writer.AddFrame(frame.Bytes.ToArray(), frame.BottomUp ? -frame.Stride : frame.Stride)
                ? unit
                : ignore(refused.Swap(held => held.Add(Refused(nameof(VideoWriter), writer.ErrorMessage)))),
        };

    private static IO<Unit> Appended(VideoWriter writer, Bitmap bitmap)
        => (bitmap.Size == new Size(writer.Width, writer.Height) ? IO.pure(bitmap) : use(() => new Bitmap(bitmap, writer.Width, writer.Height)))
            .Bind(frame => IO.lift(() => writer.AddFrame(frame) ? Fin.Succ(unit) : Fin.Fail<Unit>(Refused(nameof(VideoWriter), writer.ErrorMessage))));

    private static IO<Unit> Finished(VideoWriter writer, Seq<Error> refused)
        => IO.lift(() => (writer.Finish(), refused) switch {
            (true, { IsEmpty: true }) => Fin.Succ(unit),
            (true, var kept) => Fin.Fail<Unit>(Error.Many(kept)),
            (false, var kept) => Fin.Fail<Unit>(Error.Many(kept.Add(Refused(nameof(VideoWriter), writer.ErrorMessage)))),
        });

    private static Error Refused(string subject, string message) => Fault.Of(RhinoReason.Declined, subject, inner: Error.New(message));
}
