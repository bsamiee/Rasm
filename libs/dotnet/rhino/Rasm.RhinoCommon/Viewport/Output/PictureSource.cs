using System.Drawing;
using Rasm.Storage.Files;
using Rasm.Imaging.Pixels;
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
                use(page.Settings).Bind(static settings => Captured(Calls.Of(() => ViewCapture.CaptureToBitmap(settings)).OnMainThread, Some(settings.Resolution))))),
            Screen { Set: var set, Capture: var capture } => Views(doc, set, view => Calls.Of(() => capture.CaptureToBitmap(view))),
            Mode { Set: var set, Id: var id, Pixels: var pixels, Steps: var steps } =>
                from description in use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(id)).OnMainThread)
                from edited in EditStage.InPlace<DisplayPipelineAttributes>().Apply(description.DisplayAttributes, steps).OnMainThread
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

    private static IO<(Bitmap Bitmap, Option<double> Density)> Captured(IO<Bitmap> capture, Option<double> density = default) => use(capture).Map(bitmap => (Bitmap: bitmap, Density: density));

    private static IO<Seq<IO<(Bitmap Bitmap, Option<double> Density)>>> Views(RhinoDoc doc, ViewportSet set, Func<RhinoView, IO<Bitmap>> capture)
        => Viewports.Resolve(doc, set).Map(rows => Viewports.Views(rows).Map(view => Captured(capture(view).OnMainThread)).Strict()).OnMainThread;
}

public closed record VideoSource {
    public sealed record View(ViewportTarget Viewport, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> During, Option<Rectangle> Region = default) : VideoSource;

    public sealed record Screen(Rectangle Region, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> During) : VideoSource;

    public sealed record Drawn(ViewportTarget Viewport, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> During) : VideoSource {
        public SKSamplingOptions Sampling { get; init; } = new(SKCubicResampler.Mitchell);
    }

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
                   Drawn drawn => Viewports.With(doc, drawn.Viewport, row => Framed(row, staged, settings, drawn)),
                   Pictures { Sources: var sources } => Written(doc, staged, settings, sources),
               });

    private static IO<Unit> Watched(Func<(ViewRecorder? Product, string Message)> start, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during)
        => Scopes.Acquired(IO.lift(() => Open(start())).OnMainThread, static recorder => IO.lift(recorder.Dispose).OnMainThread)
            .Bind(recorder => Run(
                IO.lift(() => during(IO.lift(() => (recorder.FrameCount, recorder.Duration.ToDuration())).OnMainThread)).Flatten(),
                IO.lift(() => recorder.Stop() ? Fin.Succ(unit) : Refused(nameof(ViewRecorder), recorder.ErrorMessage)).OnMainThread))
            .Bracket();

    private static IO<Unit> Framed(ViewportRef row, FilePath staged, VideoSettings settings, Drawn drawn)
        => from frames in use(() => new Frames(staged, settings, drawn.Sampling))
           let id = row.Viewport.Id
           from recorded in Run(
               (from linked in HostEvent.Of<PostProcessFrameBufferEventArgs>(
                       static handler => DisplayPipeline.PostProcessFrameBuffer += handler,
                       static handler => DisplayPipeline.PostProcessFrameBuffer -= handler)
                   .Choose(args => Conversions.Present(args.Viewport.Id == id, args)).Subscribe(frames.Append).OnMainThread
                from redrawn in IO.lift(row.View.Redraw).OnMainThread
                from ran in drawn.During(frames.Progress)
                select ran).Bracket(), frames.Finish)
           select recorded;

    private static IO<Unit> Written(RhinoDoc doc, FilePath staged, VideoSettings settings, IterableNE<PictureSource> sources)
        => (from shots in toSeq(sources).MapM(source => source.Shots(doc)).Map(static rows => rows.Flatten())
            from first in IO.lift(Conversions.Required(shots.Head, subject: nameof(Pictures)))
            from opening in first
            let size = VideoSize(settings, opening.Bitmap.Size)
            from writer in use(IO.lift(() => Open((Writer(staged, settings, size, out string message), message))).OnMainThread)
            from recorded in Run(Appended(writer, opening.Bitmap).Bracket()
                >> shots.Tail.MapM(shot => shot.Bind(picture => Appended(writer, picture.Bitmap)).Bracket()).Map(unit), IO.lift(() => Finished(writer)))
            select recorded).Bracket();

    // --- [WRITERS]

    private static IO<Unit> Run(IO<Unit> record, IO<Unit> finish) => IO.env.Bind(scope => Calls.Each(Seq(record.Scoped(Some(scope)), finish)).Map(unit).Uninterrupted);

    private static Fin<T> Open<T>((T? Product, string Message) opened) where T : class => opened.Product is { } product ? product : Refused(typeof(T).Name, opened.Message);

    private static VideoWriter? Writer(FilePath staged, VideoSettings settings, Size size, out string message) => VideoWriter.Create(staged.To(), size.Width, size.Height, settings, out message);

    private static Size VideoSize(VideoSettings settings, Size source)
        => new(settings.Width is 0 ? source.Width : settings.Width, settings.Height is 0 ? source.Height : settings.Height);

    private static IO<Unit> Appended(VideoWriter writer, Bitmap bitmap)
        => (bitmap.Size == new Size(writer.Width, writer.Height) ? IO.pure(bitmap) : use(() => new Bitmap(bitmap, writer.Width, writer.Height)))
            .Bind(frame => IO.lift(() => writer.AddFrame(frame) ? Fin.Succ(unit) : Refused(nameof(VideoWriter), writer.ErrorMessage)));

    private static Fin<Unit> Finished(VideoWriter writer) => writer.Finish() ? unit : Refused(nameof(VideoWriter), writer.ErrorMessage);

    private static Fault<RhinoReason> Refused(string subject, string message) => Fault.Of(RhinoReason.Declined, subject, inner: Error.New(message));

    // --- [DRAWN_FRAMES]

    private sealed class Frames(FilePath staged, VideoSettings settings, SKSamplingOptions sampling) : IDisposable {
        private readonly Lock _gate = new();
        private Option<(VideoWriter Writer, SKImageInfo Input, SKImageInfo Output, byte[] Capture, byte[] Frame)> _buffer;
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
                _errors = Try.lift(() =>
                    from frame in _buffer.Match(Some: static held => held, None: () => Allocate(size))
                    from matched in Fault.Unless(size == new Size(frame.Input.Width, frame.Input.Height), RhinoReason.Mismatched, size)
                    from copied in Fault.Unless(args.TryCopyFrameBuffer(frame.Capture, frame.Input.RowBytes), RhinoReason.Declined, nameof(args.TryCopyFrameBuffer))
                    from scaled in Fault.Unless(ReferenceEquals(frame.Capture, frame.Frame)
                        || Scale(frame.Capture, frame.Input, frame.Frame, frame.Output, sampling), RhinoReason.Declined, frame.Output)
                    from added in frame.Writer.AddFrame(frame.Frame, frame.Output.RowBytes) ? Fin.Succ(unit) : Refused(nameof(VideoWriter), frame.Writer.ErrorMessage)
                    select added).Run().Match(Succ: _ => _errors, Fail: error => _errors.Add(error));
            }
        }

        private Fin<(VideoWriter Writer, SKImageInfo Input, SKImageInfo Output, byte[] Capture, byte[] Frame)> Allocate(Size size) {
            Size output = VideoSize(settings, size);
            return (from source in PixelExtent.Validated(size.Width, size.Height)
                    from target in PixelExtent.Validated(output.Width, output.Height)
                    let input = new SKImageInfo(source.Width, source.Height, SKColorType.Bgra8888, SKAlphaType.Opaque)
                    let surface = input.WithSize(target.Width, target.Height)
                    let capture = GC.AllocateUninitializedArray<byte>(input.BytesSize)
                    let frame = size == output ? capture : GC.AllocateUninitializedArray<byte>(surface.BytesSize)
                    from writer in Open((Writer(staged, settings, output, out string message), message))
                    select (writer, input, surface, capture, frame)).Map(held => {
                        _buffer = Some(held);
                        return held;
                    });
        }

        private static bool Scale(byte[] source, SKImageInfo input, byte[] destination, SKImageInfo output, SKSamplingOptions sampling) {
            unsafe {
                fixed (byte* read = source)
                fixed (byte* write = destination) {
                    using SKPixmap sourcePixels = new(input, (nint)read, input.RowBytes);
                    using SKPixmap destinationPixels = new(output, (nint)write, output.RowBytes);
                    return sourcePixels.ScalePixels(destinationPixels, sampling);
                }
            }
        }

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
