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

public sealed class Submission : IDisposable {
    private readonly IMTLCommandBuffer _command;
    private readonly Task<Fin<Unit>> _ended;

    private Submission(IMTLCommandBuffer command) => (_command, _ended) = (command, CommandStream.EndAsync(command));

    public IO<Unit> Completed => IO.liftAsync(environment => _ended.WaitAsync(environment.Token)).Bind(static outcome => IO.lift(outcome));

    public IO<NodaTime.Duration> Took
        => Completed.Map(_ => NodaTime.Duration.FromSeconds(_command is CommandStream stream ? stream.Took.Gpu : double.Max(_command.GpuEndTime - _command.GpuStartTime, 0d)));

    public static IO<Submission> Of(IMTLCommandBuffer command)
        => IO.lift(() => {
            Submission submission = new(command);
            ignore(command is CommandStream or { Status: MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued } ? fun(command.Commit)() : unit);
            return submission;
        });

    public IO<T> Measured<T>(Reading<T> reading)
        => Completed.Bind(_ => IO.lift(() => _command is CommandStream stream ? stream.Measured(reading) : reading.From(static asked => Fault.Of(MetalReason.Missing, asked.GetType()))));

    public void Dispose() => _command.Dispose();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class WorkEnd {
    private static readonly byte[] s_watched = GC.AllocateUninitializedArray<byte>(Environment.SystemPageSize, pinned: true);

    private static NSData Watch(Action released)
        => new(Marshal.UnsafeAddrOfPinnedArrayElement(s_watched, 0), (nuint)s_watched.Length, (_, _) => released());

    internal static Unit Follow(IMTLCommandBuffer commands, Action<Option<IMTLCommandBuffer>> ended) {
        Action<Option<IMTLCommandBuffer>>? pending = ended;
        commands.AddCompletedHandler(done => Reached(Some(done)));
        using NSData token = Watch(() => Reached(None));
        objc_setAssociatedObject((nint)commands.Handle, (nint)token.Handle, (nint)token.Handle, 1);
        return unit;

        void Reached(Option<IMTLCommandBuffer> result) {
            using NSAutoreleasePool pool = new();
            ignore(Optional(Interlocked.Exchange(ref pending, value: null)).Iter(action => ignore(Try.lift(() => action(result)).Run())));
        }
    }

    internal static Task<Fin<Unit>> EndAsync(Action<Action<Fin<Unit>>> follow) {
        TaskCompletionSource<Fin<Unit>> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
        ignore(Try.lift(() => follow(Handler(() => completion.TrySetResult(Errors.Closed)))).Run().IfFail(error => ignore(completion.TrySetResult(error))));
        return completion.Task;

        Action<Fin<Unit>> Handler(Action released) {
            NSData token = Watch(released);
            return outcome => {
                using (token)
                    _ = completion.TrySetResult(outcome);
            };
        }
    }

    [LibraryImport(Constants.ObjectiveCLibrary)]
    private static partial void objc_setAssociatedObject(nint owner, nint key, nint value, nuint policy);
}
