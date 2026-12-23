using System.Diagnostics;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ExecutionPolicy(Option<Schedule> Retry = default, Option<Func<Error, bool>> RetryWhen = default, Option<ActivitySource> Trace = default) {
    internal bool CanRetry(Replay replay, Error error)
        => StorageFailure.CanReplay(error) && !StorageReason.ContainsCancellation(error) && (replay switch {
            Replay.Once or Replay.Transactional => false,
            Replay.Atomic => StorageFailure.Aborted(error) && StorageReason.All(error, static reason => reason == StorageReason.Contended) && RetryWhen.ForAll(retry => retry(error)),
            Replay.Pure or Replay.Idempotent => RetryWhen.Match(
                Some: retry => !StorageReason.IsPermanentError(error) && retry(error),
                None: () => StorageReason.All(error, static reason => reason.IsTransient)),
        });
}
