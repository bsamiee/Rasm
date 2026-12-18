using System.Drawing;
using Rasm.Data.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport.Depth;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Viewport.Output;

// --- [MODELS] --------------------------------------------------------------------------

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
                use(page.Settings).Bind(static settings => Captured(Calls.Of(() => ViewCapture.CaptureToBitmap(settings)), Some(settings.Resolution))))),
            Screen { Set: var set, Capture: var capture } => Views(doc, set, view => Calls.Of(() => capture.CaptureToBitmap(view))),
            Mode { Set: var set, Id: var id, Pixels: var pixels, Steps: var steps } =>
                from description in use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(id)).OnMainThread)
                from edited in EditStage.InPlace<DisplayPipelineAttributes>().Apply(description.DisplayAttributes, steps)
                from views in Views(doc, set, view => Calls.Of(() => view.CaptureToBitmap(pixels.IfNone(() => view.ActiveViewport.Size), edited)))
                select views,
            Posed { Viewport: var viewport, Poses: var poses, Pixels: var pixels } =>
                from row in Viewports.Resolve(doc, viewport)
                let size = pixels.IfNone(() => row.Viewport.Size)
                from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                select poses.Map(pose => Captured(CameraView.Within(row, pose.Write, Calls.Of(() => row.View.CaptureToBitmap(size)).OnMainThread))),
            Depth { Source: var source } => IO.pure(Seq(Captured(DepthReading.Read(doc, source, static reading => reading.Grayscale)))),
            Made { Pictures: var pictures } => IO.pure(pictures.Map(static picture => Captured(picture))),
        };

    private static IO<(Bitmap Bitmap, Option<double> Density)> Captured(IO<Bitmap> capture, Option<double> density = default)
        => use(capture).Map(bitmap => (Bitmap: bitmap, Density: density));

    private static IO<Seq<IO<(Bitmap Bitmap, Option<double> Density)>>> Views(RhinoDoc doc, ViewportSet set, Func<RhinoView, IO<Bitmap>> capture)
        => Viewports.Resolve(doc, set).Map(rows => Viewports.Views(rows).Map(view => Captured(capture(view))).Strict());
}

public closed record VideoSource {
    public sealed record View(ViewportTarget Viewport, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> During, Option<Rectangle> Region = default) : VideoSource;

    public sealed record Screen(Rectangle Region, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> During) : VideoSource;

    public sealed record Drawn(ViewportTarget Viewport, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> During) : VideoSource;

    public sealed record Pictures(IterableNE<PictureSource> Sources) : VideoSource;

    // --- [RECORDING]

    internal IO<Unit> Recorded(RhinoDoc doc, FilePath staged, VideoSettings settings)
        => IO.lift(() => Fault.Unless(
               settings is { FramesPerSecond: >= 1 and <= 240, BitRate: >= 0, Width: >= 0, Height: >= 0 }
                   && (this is Pictures or Drawn || settings.PlaybackSpeed is >= 0.1d and <= 1000d),
               RhinoReason.OutOfRange, (settings.FramesPerSecond, settings.BitRate, settings.Width, settings.Height, settings.PlaybackSpeed))).Bind(_ => this switch {
                   View { Region: var region } when region.Exists(static area => !area.IsEmpty && !Viewports.ContainsPixels(area)) =>
                       IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, region)),
                   Screen { Region: var region } when !Viewports.ContainsPixels(region) => IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, region)),
                   View { Viewport: var viewport, During: var during, Region: var region } => Viewports.With(doc, viewport, row =>
                       Watched(() => (ViewRecorder.Start(row.View, region.IfNone(Rectangle.Empty), staged.To(), settings, out string message), message), during)),
                   Screen { Region: var region, During: var during } =>
                       Watched(() => (ViewRecorder.StartScreenRegion(region, staged.To(), settings, out string message), message), during),
                   Drawn { Viewport: var viewport, During: var during } => Viewports.With(doc, viewport, row => Framed(row, staged, settings, during)),
                   Pictures { Sources: var sources } => Written(doc, staged, settings, sources),
               });

    private static IO<Unit> Watched(Func<(ViewRecorder? Product, string Message)> start, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during)
        => Scopes.Acquired(IO.lift(() => Open(start())).OnMainThread, static recorder => IO.lift(recorder.Dispose).OnMainThread)
            .Bind(recorder => Run(
                IO.lift(() => during(IO.lift(() => (recorder.FrameCount, recorder.Duration.ToDuration())).OnMainThread)).Flatten(),
                IO.lift(() => recorder.Stop() ? Fin.Succ(unit) : Refused(nameof(ViewRecorder), recorder.ErrorMessage)).OnMainThread))
            .Bracket();

    private static IO<Unit> Framed(ViewportRef row, FilePath staged, VideoSettings settings, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during)
        => from frames in use(() => new Frames(staged, settings))
           let id = row.Viewport.Id
           from recorded in Run(
               (from linked in HostEvent.Of<PostProcessFrameBufferEventArgs>(
                       static handler => DisplayPipeline.PostProcessFrameBuffer += handler,
                       static handler => DisplayPipeline.PostProcessFrameBuffer -= handler)
                   .Choose(args => Conversions.Present(args.Viewport.Id == id, args)).Subscribe(frames.Append).OnMainThread
                from drawn in IO.lift(row.View.Redraw).OnMainThread
                from ran in during(frames.Progress)
                select ran).Bracket(), frames.Finish)
           select recorded;

    private static IO<Unit> Written(RhinoDoc doc, FilePath staged, VideoSettings settings, IterableNE<PictureSource> sources)
        => (from shots in toSeq(sources).MapM(source => source.Shots(doc)).Map(static rows => rows.Flatten())
            from first in IO.lift(Conversions.Required(shots.Head, subject: nameof(Pictures)))
            from opening in first
            let size = new Size(settings.Width is 0 ? opening.Bitmap.Width : settings.Width, settings.Height is 0 ? opening.Bitmap.Height : settings.Height)
            from writer in use(IO.lift(() => Open((Writer(staged, settings, size, out string message), message))).OnMainThread)
            from recorded in Run(Appended(writer, opening.Bitmap).Bracket()
                >> shots.Tail.MapM(shot => shot.Bind(picture => Appended(writer, picture.Bitmap)).Bracket()).Map(unit), IO.lift(() => Finished(writer)))
            select recorded).Bracket();

    // --- [WRITERS]

    private static IO<Unit> Run(IO<Unit> record, IO<Unit> finish) => IO.env.Bind(scope => Calls.Each(Seq(record.Scoped(Some(scope)), finish)).Map(unit).Uninterrupted);

    private static Fin<T> Open<T>((T? Product, string Message) opened) where T : class => opened.Product is { } product ? product : Refused(typeof(T).Name, opened.Message);

    private static VideoWriter? Writer(FilePath staged, VideoSettings settings, Size size, out string message)
        => VideoWriter.Create(staged.To(), size.Width, size.Height, settings, out message);

    private static IO<Unit> Appended(VideoWriter writer, Bitmap bitmap)
        => (bitmap.Size == new Size(writer.Width, writer.Height) ? IO.pure(bitmap) : use(() => new Bitmap(bitmap, writer.Width, writer.Height)))
            .Bind(frame => IO.lift(() => writer.AddFrame(frame) ? Fin.Succ(unit) : Refused(nameof(VideoWriter), writer.ErrorMessage)));

    private static Fin<Unit> Finished(VideoWriter writer) => writer.Finish() ? unit : Refused(nameof(VideoWriter), writer.ErrorMessage);

    private static Fault<RhinoReason> Refused(string subject, string message) => Fault.Of(RhinoReason.Declined, subject, inner: Error.New(message));

    // --- [DRAWN_FRAMES]

    private sealed class Frames(FilePath staged, VideoSettings settings) : IDisposable {
        private readonly System.Threading.Lock _gate = new();
        private Option<(VideoWriter Writer, byte[] Pixels, int Stride)> _buffer;
        private Seq<Error> _errors;

        internal IO<(int Frames, NodaTime.Duration Elapsed)> Progress
            => IO.lift(() => {
                lock (_gate) {
                    int count = _buffer.Map(static frame => frame.Writer.FrameCount).IfNone(0);
                    return (count, NodaTime.Duration.FromSeconds((double)count / settings.FramesPerSecond));
                }
            });

        internal void Append(PostProcessFrameBufferEventArgs args) {
            lock (_gate) {
                Size size = args.FrameBufferSize;
                _errors = Try.lift<Unit>(() =>
                    from frame in _buffer.Match<Fin<(VideoWriter Writer, byte[] Pixels, int Stride)>>(Some: static held => held, None: () => Allocate(size))
                    from matched in Fault.Unless(size == new Size(frame.Writer.Width, frame.Writer.Height), RhinoReason.Mismatched, size)
                    from copied in Fault.Unless(args.TryCopyFrameBuffer(frame.Pixels, frame.Stride), RhinoReason.Declined, nameof(args.TryCopyFrameBuffer))
                    from added in frame.Writer.AddFrame(frame.Pixels, frame.Stride) ? Fin.Succ(unit) : Refused(nameof(VideoWriter), frame.Writer.ErrorMessage)
                    select added).Run().Match(Succ: _ => _errors, Fail: error => _errors.Add(error));
            }
        }

        private Fin<(VideoWriter Writer, byte[] Pixels, int Stride)> Allocate(Size size)
            => PixelExtent.Validated(size.Width, size.Height).Bind(extent => {
                int stride = extent.Width * DisplayPixelFormat.Bgra8.Layout.GetBytesPerPixel();
                byte[] bytes = GC.AllocateUninitializedArray<byte>(stride * extent.Height);
                return Open((Writer(staged, settings, size, out string message), message)).Map(writer => {
                    _buffer = Some((writer, bytes, stride));
                    return (writer, bytes, stride);
                });
            });

        internal IO<Unit> Finish
            => IO.lift(() => {
                lock (_gate) {
                    Fin<Unit> written = _buffer.Match(
                        Some: static frame => Finished(frame.Writer),
                        None: () => Fault.Of(RhinoReason.Missing, nameof(Drawn)));
                    Fin<Unit> copied = _errors.IsEmpty ? unit : Error.Many(_errors);
                    return (written, copied).Apply(static (_, _) => unit).As();
                }
            });

        public void Dispose() {
            lock (_gate)
                _buffer.Iter(static frame => frame.Writer.Dispose());
        }
    }
}
