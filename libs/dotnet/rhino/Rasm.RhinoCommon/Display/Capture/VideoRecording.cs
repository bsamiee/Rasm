using System.Drawing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VideoRecording {
    private sealed class Frames(FilePath staged, VideoSettings settings, SKSamplingOptions sampling) : IDisposable {
        private readonly Lock _gate = new();
        private Option<(VideoWriter Writer, SKImageInfo Input, SKImageInfo Output, byte[] Capture, byte[] Frame)> _buffer;
        private Seq<Error> _errors;
        private bool _closed;

        internal IO<(int Frames, NodaTime.Duration Elapsed)> Progress
            => IO.lift(() => {
                lock (_gate) {
                    int count = _buffer.Map(static frame => frame.Writer.FrameCount).IfNone(0);
                    return (count, NodaTime.Duration.FromSeconds((double)count / settings.FramesPerSecond));
                }
            });

        internal IO<Unit> Finish
            => IO.lift(() => {
                lock (_gate) {
                    _closed = true;
                    Fin<Unit> written = _buffer.Match(
                        Some: static frame => Finished(frame.Writer),
                        None: () => Fault.Of(RhinoReason.Missing, nameof(Frames)));
                    Fin<Unit> copied = _errors.IsEmpty ? unit : Error.Many(_errors);
                    return (written, copied).Apply(static (_, _) => unit).As();
                }
            });

        internal void Append(PostProcessFrameBufferEventArgs args) {
            lock (_gate) {
                if (_closed) return;
                Size size = args.FrameBufferSize;
                _errors = Try.lift(() =>
                    from frame in _buffer.Match(Some: static held => held, None: () => Allocate(size))
                    from matched in Fault.Unless(size == new Size(frame.Input.Width, frame.Input.Height), RhinoReason.Mismatched, size)
                    from copied in Fault.Unless(args.TryCopyFrameBuffer(frame.Capture, frame.Input.RowBytes, preserveAlpha: true), RhinoReason.Declined, nameof(args.TryCopyFrameBuffer))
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
                    from writer in Writer(staged, settings, output)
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

        public void Dispose() {
            lock (_gate) {
                _closed = true;
                _buffer.Iter(static frame => frame.Writer.Dispose());
                _buffer = None;
            }
        }
    }

    private readonly Option<ViewportTarget> _viewport;
    private readonly Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> _during;

    public Option<Rectangle> Region { get; init; }
    public Option<SKSamplingOptions> Drawn { get; init; }

    public VideoRecording(ViewportTarget viewport, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during) => (_viewport, _during) = (Some(viewport), during);
    public VideoRecording(Rectangle screen, Func<IO<(int Frames, NodaTime.Duration Elapsed)>, IO<Unit>> during) => (Region, _during) = (Some(screen), during);

    // --- [RECORDING]

    internal static IO<Unit> Written(RhinoDoc doc, FilePath staged, VideoSettings settings, Seq<CaptureSource> sources)
        => (IO.lift(Fault.Unless(settings is { FramesPerSecond: >= 1 and <= 240, BitRate: >= 0, Width: >= 0, Height: >= 0 }, RhinoReason.OutOfRange,
                (settings.FramesPerSecond, settings.BitRate, settings.Width, settings.Height)))
            >> (sources is [var only] && only is VideoRecording recording ? recording.Recorded(doc, staged, settings) : Filmed(doc, staged, settings, sources))).Bracket();

    private IO<Unit> Recorded(RhinoDoc doc, FilePath staged, VideoSettings settings)
        => IO.lift(() => Fault.Unless(Drawn.IsSome ? Region.IsNone : settings.PlaybackSpeed is >= 0.1d and <= 1000d && Region.ForAll(Viewports.ContainsPixels),
               RhinoReason.OutOfRange, (settings.PlaybackSpeed, Region)))
           >> _viewport.Match(
               Some: viewport => Viewports.With(doc, viewport, row => Drawn.Match(
                   Some: sampling => Framed(doc, row, staged, settings, sampling),
                   None: () => Watched(() => (ViewRecorder.Start(row.View, Region.IfNone(Rectangle.Empty), staged.To(), settings, out string message), message)))),
               None: () => Watched(() => (ViewRecorder.StartScreenRegion(Region.IfNone(Rectangle.Empty), staged.To(), settings, out string message), message)));

    private IO<Unit> Watched(Func<(ViewRecorder? Product, string Message)> start)
        => IO.lift(() => Open(start)).OnMainThread.Using(
            recorder => _during(IO.lift(() => (recorder.FrameCount, recorder.Duration.ToDuration())).OnMainThread),
            static recorder => IO.lift(() => recorder.Stop() ? Fin.Succ(unit) : Refused(nameof(ViewRecorder), recorder.ErrorMessage))
                .Ensuring(IO.lift(recorder.Dispose)).OnMainThread);

    private IO<Unit> Framed(RhinoDoc doc, ViewportRef row, FilePath staged, VideoSettings settings, SKSamplingOptions sampling)
        => use(() => new Frames(staged, settings, sampling)).Bind(frames =>
            (from target in IO.lift(() => (Document: doc.RuntimeSerialNumber, View: row.View.RuntimeSerialNumber, row.Id)).OnMainThread
             from linked in HostEvent.Of<PostProcessFrameBufferEventArgs>(
                       static handler => DisplayPipeline.PostProcessFrameBuffer += handler,
                       static handler => DisplayPipeline.PostProcessFrameBuffer -= handler)
                   .Choose(args => Conversions.Present(args.Viewport is { Id: var id, ParentView: { } view } && id == target.Id && view.RuntimeSerialNumber == target.View
                       && (args.RhinoDoc ?? view.Document)?.RuntimeSerialNumber == target.Document && !args.Display.IsCapturing, args))
                   .Subscribe(frames.Append).OnMainThread
             from redrawn in IO.lift(row.View.Redraw).OnMainThread
             from ran in _during(frames.Progress)
             select ran).Bracket().Ensuring(frames.Finish));

    private static IO<Unit> Filmed(RhinoDoc doc, FilePath staged, VideoSettings settings, Seq<CaptureSource> sources)
        => from shots in sources.MapM(source => source.Shots(doc)).Map(static rows => rows.Flatten())
           from first in IO.lift(Conversions.Required(shots.Head, subject: nameof(sources)))
           from opening in Scopes.Owned(first)
           from writer in use(IO.lift(() => Writer(staged, settings, VideoSize(settings, opening.Value.Bitmap.Size))).OnMainThread)
           from recorded in (Appended(writer, opening.Value.Bitmap).Bracket().Ensuring(opening.Release)
               >> shots.Tail.IterM(shot => shot.Bind(picture => Appended(writer, picture.Bitmap)).Bracket())).Ensuring(IO.lift(() => Finished(writer)))
           select recorded;

    // --- [WRITING]

    private static Fin<T> Open<T>(Func<(T? Product, string Message)> start) where T : class {
        (T? product, string message) = start();
        return product is null ? Refused(typeof(T).Name, message) : product;
    }

    private static Fin<VideoWriter> Writer(FilePath staged, VideoSettings settings, Size size)
        => Open(() => (VideoWriter.Create(staged.To(), size.Width, size.Height, settings, out string message), message));

    private static Size VideoSize(VideoSettings settings, Size source)
        => new(settings.Width is 0 ? source.Width : settings.Width, settings.Height is 0 ? source.Height : settings.Height);

    private static IO<Unit> Appended(VideoWriter writer, Bitmap bitmap)
        => (bitmap.Size == new Size(writer.Width, writer.Height) ? IO.pure(bitmap) : use(() => new Bitmap(bitmap, writer.Width, writer.Height)))
            .Bind(frame => IO.lift(() => writer.AddFrame(frame) ? Fin.Succ(unit) : Refused(nameof(VideoWriter), writer.ErrorMessage)));

    private static Fin<Unit> Finished(VideoWriter writer) => writer.Finish() ? unit : Refused(nameof(VideoWriter), writer.ErrorMessage);
    private static Fault<RhinoReason> Refused(string subject, string message) => Fault.Of(RhinoReason.Declined, subject, inner: Error.New(message));
}
