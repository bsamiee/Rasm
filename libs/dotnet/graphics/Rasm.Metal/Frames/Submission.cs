using System.ComponentModel;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Work a renderer has committed. What it reads and writes stays until the GPU ends, whether or not anyone waits")]
public sealed class Submission : IDisposable {
    private readonly CommandStream _stream;

    internal Submission(CommandStream stream) => _stream = stream;

    [Description("Waits for the GPU. Cancelling ends the wait and leaves the work running")]
    public IO<Unit> Completed
        => IO.liftAsync(environment => CommandStream.SubmitAsync(_stream, environment.Token)).Bind(static outcome => IO.lift(outcome));

    [Description("Values measured in the frame, once it has ended")]
    public IO<HashMap<Picture.Measured, MeasuredValue>> Readings => Completed.Bind(_ => IO.lift(_stream.Measured));

    [Description("Time from the first command starting on the GPU to the last one ending")]
    public IO<NodaTime.Duration> Took
        => Completed.Map(_ => NodaTime.Duration.FromSeconds(
            double.Max(_stream.GpuEndTime - _stream.FirstTimes.Map(static first => first.GpuStart).IfNone(_stream.GpuStartTime), 0d)));

    public void Dispose() => _stream.Dispose();
}
