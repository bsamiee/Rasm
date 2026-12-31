using System.Runtime.InteropServices;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Analysis;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union GpuCommands(IMTLCommandBuffer, MTL4CommitOptions, (IMTLSharedEvent Event, ulong Value)) {
    public Unit Keep(IDisposable owner)
        => this switch {
            CommandStream stream => stream.Resources.Keep(owner),
            IMTLCommandBuffer or MTL4CommitOptions or ValueTuple<IMTLSharedEvent, ulong> => ignore(EndAsync().ContinueWith(_ => owner.Dispose(), TaskScheduler.Default)),
        };

    internal Task<Fin<Unit>> EndAsync()
        => this switch {
            CommandStream stream => CommandStream.EndAsync(stream),
            IMTLCommandBuffer { Status: MTLCommandBufferStatus.Committed or MTLCommandBufferStatus.Scheduled } running
                => CommandStream.EndAsync(Optional(Runtime.GetINativeObject<IMTLCommandBuffer>(running.Handle, owns: false)).IfNone(running)),
            IMTLCommandBuffer command => CommandStream.EndAsync(command),
            MTL4CommitOptions commit => WorkEnd.EndAsync(end => commit.AddFeedbackHandler(feedback => end(feedback.Error is null ? unit : Errors.Closed))),
            ValueTuple<IMTLSharedEvent, ulong>(var signaled, var value) => WorkEnd.EndAsync(end => signaled.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) => end(Errors.Closed))),
        };
}

internal sealed partial class WorkEnd(Action<Option<IMTLCommandBuffer>> ended) {
    private static readonly byte[] s_watched = GC.AllocateUninitializedArray<byte>(Environment.SystemPageSize, pinned: true);

    private Action<Option<IMTLCommandBuffer>>? _ended = ended;

    internal NSData Watch() => new(Marshal.UnsafeAddrOfPinnedArrayElement(s_watched, 0), (nuint)s_watched.Length, (_, _) => Reached(None));

    internal static Unit Follow(IMTLCommandBuffer commands, Action<Option<IMTLCommandBuffer>> ended) {
        WorkEnd end = new(ended);
        commands.AddCompletedHandler(done => end.Reached(Some(done)));
        using NSData watch = end.Watch();
        objc_setAssociatedObject((nint)commands.Handle, (nint)watch.Handle, (nint)watch.Handle, 1);
        return unit;
    }

    internal static Task<Fin<Unit>> EndAsync(Action<Action<Fin<Unit>>> follow) {
        TaskCompletionSource<Fin<Unit>> ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Action<Action> watched = release => follow(outcome => {
            ignore(ended.TrySetResult(outcome));
            release();
        });
        watched(new WorkEnd(_ => ended.TrySetResult(Errors.Closed)).Watch().Dispose);
        return ended.Task;
    }

    private void Reached(Option<IMTLCommandBuffer> commands) {
        using NSAutoreleasePool pool = new();
        ignore(Optional(Interlocked.Exchange(ref _ended, value: null)).Iter(action => ignore(Try.lift(() => action(commands)).Run())));
    }

    [LibraryImport(Constants.ObjectiveCLibrary)]
    private static partial void objc_setAssociatedObject(nint owner, nint key, nint value, nuint policy);
}

public sealed class Submission : IDisposable {
    private readonly IMTLCommandBuffer _command;
    private readonly Task<Fin<Unit>> _ended;

    private Submission(IMTLCommandBuffer command) => (_command, _ended) = (command, CommandStream.EndAsync(command));

    public static IO<Submission> Of(IMTLCommandBuffer command)
        => IO.lift(() => {
            Submission submission = new(command);
            ignore(command is CommandStream or { Status: MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued } ? fun(command.Commit)() : unit);
            return submission;
        });

    public IO<Unit> Completed => IO.liftAsync(environment => _ended.WaitAsync(environment.Token)).Bind(static outcome => IO.lift(outcome));

    public IO<T> Measured<T>(Reading<T> reading)
        => Completed.Bind(_ => IO.lift(() => _command is CommandStream stream ? stream.Measured(reading) : reading.From(static asked => Fault.Of(MetalReason.Missing, asked.GetType()))));

    public IO<NodaTime.Duration> Took
        => Completed.Map(_ => NodaTime.Duration.FromSeconds(_command is CommandStream stream ? stream.Took.Gpu : double.Max(_command.GpuEndTime - _command.GpuStartTime, 0d)));

    public void Dispose() => _command.Dispose();
}
