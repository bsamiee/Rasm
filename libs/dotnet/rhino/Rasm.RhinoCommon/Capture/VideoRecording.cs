using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A film of a view, or of a part of the screen, for as long as the work given with it runs. The work can read how much is recorded")]
public sealed record VideoRecording {
    private readonly Option<ViewportTarget> _viewport;
    private readonly Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> _during;

    public VideoRecording(ViewportTarget viewport, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during) => (_viewport, _during) = (Some(viewport), during);

    public VideoRecording(Rectangle screen, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during) => (Region, _during) = (Some(screen), during);

    [Description("Part of the view to record, all of it without one")]
    public Option<Rectangle> Region { get; init; }

    [Description("Takes one frame each time the view is drawn, scaled this way to the size of the film, in place of frames at even times from the screen")]
    public Option<SKSamplingOptions> Drawn { get; init; }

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
            return (from sized in Fault.Unless(size is { Width: > 0, Height: > 0 } && output is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, (size, output))
                    let input = new SKImageInfo(size.Width, size.Height, SKColorType.Bgra8888, SKAlphaType.Opaque)
                    let surface = input.WithSize(output.Width, output.Height)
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
                        None: () => Fault.Of(RhinoReason.Missing, nameof(Frames)));
                    Fin<Unit> copied = _errors.IsEmpty ? unit : Error.Many(_errors);
                    return (written, copied).Apply(static (_, _) => unit).As();
                }
            });

        public void Dispose() {
            lock (_gate)
                _buffer.Iter(static frame => frame.Writer.Dispose());
        }
    }

    // --- [RECORDING]

    internal static IO<Unit> Written(RhinoDoc doc, FilePath staged, VideoSettings settings, Seq<CaptureSource> sources)
        => (IO.lift(Fault.Unless(settings is { FramesPerSecond: >= 1 and <= 240, BitRate: >= 0, Width: >= 0, Height: >= 0 }, RhinoReason.OutOfRange,
                (settings.FramesPerSecond, settings.BitRate, settings.Width, settings.Height)))
            >> (sources is [var only] && only is VideoRecording recording ? recording.Recorded(doc, staged, settings) : Filmed(doc, staged, settings, sources))).Bracket();

    private IO<Unit> Recorded(RhinoDoc doc, FilePath staged, VideoSettings settings)
        => from valid in IO.lift(() => Fault.Unless(Drawn.IsSome ? Region.IsNone : settings.PlaybackSpeed is >= 0.1d and <= 1000d && Region.ForAll(Viewports.ContainsPixels),
               RhinoReason.OutOfRange, (settings.PlaybackSpeed, Region)))
           from recorded in _viewport.Match(
               Some: viewport => Viewports.With(doc, viewport, row => Drawn.Match(
                   Some: sampling => Framed(row, staged, settings, sampling, _during),
                   None: () => Watched(() => (ViewRecorder.Start(row.View, Region.IfNone(Rectangle.Empty), staged.To(), settings, out string message), message), _during))),
               None: () => Watched(() => (ViewRecorder.StartScreenRegion(Region.IfNone(Rectangle.Empty), staged.To(), settings, out string message), message), _during))
           select recorded;

    private static IO<Unit> Watched(Func<(ViewRecorder? Product, string Message)> start, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during)
        => IO.lift(() => Open(start())).OnMainThread.Using(
            recorder => during(IO.lift(() => (recorder.FrameCount, recorder.Duration.ToDuration())).OnMainThread),
            static recorder => IO.lift(() => recorder.Stop() ? Fin.Succ(unit) : Refused(nameof(ViewRecorder), recorder.ErrorMessage))
                .Ensuring(IO.lift(recorder.Dispose)).OnMainThread);

    private static IO<Unit> Framed(ViewportRef row, FilePath staged, VideoSettings settings, SKSamplingOptions sampling, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during)
        => use(() => new Frames(staged, settings, sampling)).Bind(frames =>
            (from linked in HostEvent.Of<PostProcessFrameBufferEventArgs>(
                       static handler => DisplayPipeline.PostProcessFrameBuffer += handler,
                       static handler => DisplayPipeline.PostProcessFrameBuffer -= handler)
                   .Choose(args => Conversions.Present(args.Viewport?.Id == row.Id, args)).Subscribe(frames.Append).OnMainThread
             from redrawn in IO.lift(row.View.Redraw).OnMainThread
             from ran in during(frames.Progress)
             select ran).Bracket().Ensuring(frames.Finish));

    private static IO<Unit> Filmed(RhinoDoc doc, FilePath staged, VideoSettings settings, Seq<CaptureSource> sources)
        => from shots in sources.MapM(source => source.Shots(doc)).Map(static rows => rows.Flatten())
           from first in IO.lift(Conversions.Required(shots.Head, subject: nameof(sources)))
           from opening in first
           let size = VideoSize(settings, opening.Bitmap.Size)
           from writer in use(IO.lift(() => Open((Writer(staged, settings, size, out string message), message))).OnMainThread)
           from recorded in (Appended(writer, opening.Bitmap).Bracket()
               >> shots.Tail.IterM(shot => shot.Bind(picture => Appended(writer, picture.Bitmap)).Bracket())).Ensuring(IO.lift(() => Finished(writer)))
           select recorded;

    // --- [WRITING]

    private static Fin<T> Open<T>((T? Product, string Message) opened) where T : class => opened.Product is { } product ? product : Refused(typeof(T).Name, opened.Message);

    private static VideoWriter? Writer(FilePath staged, VideoSettings settings, Size size, out string message) => VideoWriter.Create(staged.To(), size.Width, size.Height, settings, out message);

    private static Size VideoSize(VideoSettings settings, Size source)
        => new(settings.Width is 0 ? source.Width : settings.Width, settings.Height is 0 ? source.Height : settings.Height);

    private static IO<Unit> Appended(VideoWriter writer, Bitmap bitmap)
        => (bitmap.Size == new Size(writer.Width, writer.Height) ? IO.pure(bitmap) : use(() => new Bitmap(bitmap, writer.Width, writer.Height)))
            .Bind(frame => IO.lift(() => writer.AddFrame(frame) ? Fin.Succ(unit) : Refused(nameof(VideoWriter), writer.ErrorMessage)));

    private static Fin<Unit> Finished(VideoWriter writer) => writer.Finish() ? unit : Refused(nameof(VideoWriter), writer.ErrorMessage);

    private static Fault<RhinoReason> Refused(string subject, string message) => Fault.Of(RhinoReason.Declined, subject, inner: Error.New(message));
}
