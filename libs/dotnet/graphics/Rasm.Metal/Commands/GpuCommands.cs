using System.ComponentModel;
using System.Runtime.InteropServices;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Analysis;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("GPU work that can end: a Metal 3 command buffer, one commit of a Metal 4 queue, or work of another queue, device or process that ends with a shared event reaching a value")]
public readonly union GpuCommands(IMTLCommandBuffer, MTL4CommitOptions, (IMTLSharedEvent Event, ulong Value)) {
    [Description("Disposes of the owner once these commands end, whether they succeed or fail, or once they are gone without having reached the GPU. A Metal 3 buffer that is dropped lets go as it is disposed of. Call it before a Metal 4 commit is submitted")]
    public Unit Keep(IDisposable owner) {
        return this switch {
            CommandStream stream => stream.Resources.Keep(owner),
            IMTLCommandBuffer { Status: MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued } command => WorkEnd.Follow(command, _ => owner.Dispose()),
            IMTLCommandBuffer command => ignore(CommandStream.EndAsync(command).ContinueWith(_ => owner.Dispose(), TaskScheduler.Default)),
            MTL4CommitOptions commit => Ended(end => commit.AddFeedbackHandler(_ => end.Reached(None))),
            ValueTuple<IMTLSharedEvent, ulong>(var signaled, var value) => Ended(end => signaled.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) => end.Reached(None))),
        };

        Unit Ended(Action<WorkEnd> follow) {
            follow(new WorkEnd(_ => owner.Dispose()));
            return unit;
        }
    }
}

[Description("An action that runs once, when some work ends or is gone without having reached the GPU. It is given the command buffer that ended, and none where there is no such buffer any more")]
internal sealed partial class WorkEnd(Action<Option<IMTLCommandBuffer>> ended) {
    [Description("Memory a watch over a buffer names. Nobody reads it, and data without memory would be one object for the whole process")]
    private static readonly byte[] s_watched = GC.AllocateUninitializedArray<byte>(Environment.SystemPageSize, pinned: true);

    private GCHandle<Action<Option<IMTLCommandBuffer>>> _ended = new(ended);
    private int _reached;

    ~WorkEnd() => _ = ThreadPool.UnsafeQueueUserWorkItem(static end => end.Reached(None), this, preferLocal: false);

    [Description("Follows a buffer that is not committed yet to its end. One nobody commits takes this watch along as Metal frees it")]
    internal static Unit Follow(IMTLCommandBuffer commands, Action<Option<IMTLCommandBuffer>> ended) {
        WorkEnd end = new(ended);
        commands.AddCompletedHandler(done => end.Reached(Some(done)));
        using NSData watch = new(Marshal.UnsafeAddrOfPinnedArrayElement(s_watched, 0), (nuint)s_watched.Length, (_, _) => end.Reached(None));
        objc_setAssociatedObject((nint)commands.Handle, (nint)watch.Handle, (nint)watch.Handle, 1);
        return unit;
    }

    internal void Reached(Option<IMTLCommandBuffer> commands) {
        if (Interlocked.Exchange(ref _reached, 1) is not 0)
            return;

        GC.SuppressFinalize(this);
        Action<Option<IMTLCommandBuffer>> action = _ended.Target;
        _ended.Dispose();
        using NSAutoreleasePool pool = new();
        ignore(Try.lift(() => action(commands)).Run());
    }

    [LibraryImport(Constants.ObjectiveCLibrary)]
    private static partial void objc_setAssociatedObject(nint owner, nint key, nint value, nuint policy);
}

[Description("Work a renderer has committed. What it reads and writes stays until the GPU ends, whether or not anyone waits")]
public sealed class Submission : IDisposable {
    private readonly IMTLCommandBuffer _command;
    private readonly Task<Fin<Unit>> _ended;

    private Submission(IMTLCommandBuffer command) => (_command, _ended) = (command, CommandStream.EndAsync(command));

    [Description("Commits a command buffer unless its owner already has, to be waited for as a renderer's own work is")]
    public static IO<Submission> Of(IMTLCommandBuffer command)
        => IO.lift(() => {
            Submission submission = new(command);
            ignore(command is CommandStream or { Status: MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued } ? fun(command.Commit)() : unit);
            return submission;
        });

    [Description("Waits for the GPU. Cancelling ends the wait and leaves the work running")]
    public IO<Unit> Completed => IO.liftAsync(environment => _ended.WaitAsync(environment.Token)).Bind(static outcome => IO.lift(outcome));

    [Description("The value of a reading the frame was encoded with, once it has ended. Commands a renderer did not record measure none")]
    public IO<T> Measured<T>(Reading<T> reading)
        => Completed.Bind(_ => IO.lift(() => _command is CommandStream stream ? stream.Measured(reading) : reading.From(static asked => Fault.Of(MetalReason.Missing, asked.GetType()))));

    [Description("Time from the first command starting on the GPU to the last one ending")]
    public IO<NodaTime.Duration> Took
        => Completed.Map(_ => NodaTime.Duration.FromSeconds(double.Max(_command.GpuEndTime
            - Optional(_command as CommandStream).Bind(static stream => stream.FirstTimes).Map(static first => first.GpuStart).IfNone(_command.GpuStartTime), 0d)));

    public void Dispose() => _command.Dispose();
}
