using System.ComponentModel;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Analysis;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("GPU work that can end: a Metal 3 command buffer, one commit of a Metal 4 queue, or work of another queue, device or process that ends with a shared event reaching a value")]
public readonly union GpuCommands(IMTLCommandBuffer, MTL4CommitOptions, (IMTLSharedEvent Event, ulong Value)) {
    [Description("Disposes of the owner once these commands end, whether they succeed or fail, or once nobody holds them any more where they never reached the GPU. Call it before a Metal 4 commit is submitted")]
    public Unit Keep(IDisposable owner) {
        return this switch {
            CommandStream stream => stream.Resources.Keep(owner),
            IMTLCommandBuffer { Status: MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued } command => Ended(end => command.AddCompletedHandler(_ => end.Reached())),
            IMTLCommandBuffer command => ignore(CommandStream.SubmitAsync(command).ContinueWith(_ => owner.Dispose(), TaskScheduler.Default)),
            MTL4CommitOptions commit => Ended(end => commit.AddFeedbackHandler(_ => end.Reached())),
            ValueTuple<IMTLSharedEvent, ulong>(var signaled, var value) => Ended(end => signaled.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) => end.Reached())),
        };

        Unit Ended(Action<WorkEnd> follow) {
            follow(new WorkEnd(owner.Dispose));
            return unit;
        }
    }
}

[Description("An action that runs once, when the handler of some work reaches its end, or when Metal lets go of that handler because the work was dropped before the GPU had it")]
internal sealed class WorkEnd(Action ended) {
    private GCHandle<Action> _ended = new(ended);
    private int _reached;

    ~WorkEnd() => _ = ThreadPool.UnsafeQueueUserWorkItem(static end => end.Reached(), this, preferLocal: false);

    internal void Reached() {
        if (Interlocked.Exchange(ref _reached, 1) is not 0)
            return;

        GC.SuppressFinalize(this);
        Action action = _ended.Target;
        _ended.Dispose();
        ignore(Try.lift(action).Run());
    }
}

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
        => Completed.Bind(_ => IO.lift(() => _command is CommandStream stream ? stream.Measured(reading) : reading.From(static asked => Fault.Of(MetalReason.Missing, asked.GetType()))));

    [Description("Time from the first command starting on the GPU to the last one ending")]
    public IO<NodaTime.Duration> Took
        => Completed.Map(_ => NodaTime.Duration.FromSeconds(double.Max(_command.GpuEndTime
            - Optional(_command as CommandStream).Bind(static stream => stream.FirstTimes).Map(static first => first.GpuStart).IfNone(_command.GpuStartTime), 0d)));

    public void Dispose() => _command.Dispose();
}
