using System.ComponentModel;
using Metal;
using Rasm.Imaging.Analysis;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Work a renderer has committed. What it reads and writes stays until the GPU ends, whether or not anyone waits")]
public sealed class Submission : IDisposable {
    private readonly IMTLCommandBuffer _command;

    private Submission(IMTLCommandBuffer command) => _command = command;

    [Description("Commits a command buffer unless its owner already has, to be waited for as a renderer's own work is")]
    public static IO<Submission> Of(IMTLCommandBuffer command)
        => IO.lift(() => {
            ignore(CommandStream.SubmitAsync(command));
            return new Submission(command);
        });

    [Description("Waits for the GPU. Cancelling ends the wait and leaves the work running")]
    public IO<Unit> Completed
        => IO.liftAsync(environment => CommandStream.SubmitAsync(_command, environment.Token)).Bind(static outcome => IO.lift(outcome));

    [Description("The value of a reading the frame was encoded with, once it has ended. Commands a renderer did not record measure none")]
    public IO<T> Measured<T>(Reading<T> reading)
        => Completed.Bind(_ => IO.lift(() => _command is CommandStream stream ? stream.Measured(reading) : reading.From(static _ => None)));

    [Description("Time from the first command starting on the GPU to the last one ending")]
    public IO<NodaTime.Duration> Took
        => Completed.Map(_ => NodaTime.Duration.FromSeconds(double.Max(_command.GpuEndTime
            - Optional(_command as CommandStream).Bind(static stream => stream.FirstTimes).Map(static first => first.GpuStart).IfNone(_command.GpuStartTime), 0d)));

    public void Dispose() => _command.Dispose();
}
