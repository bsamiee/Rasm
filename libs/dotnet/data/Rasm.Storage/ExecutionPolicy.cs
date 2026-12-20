using System.Diagnostics;

namespace Rasm.Storage;

public sealed record ExecutionPolicy(Option<Schedule> Retry = default, Option<Func<Error, bool>> RetryWhen = default, Option<ActivitySource> Trace = default) {
    internal bool CanRetry(Replay replay, Error error)
        => replay switch {
            Replay.Once or Replay.Transactional => false,
            Replay.Atomic => StorageReason.All(error, static reason => reason == StorageReason.Contended) && RetryWhen.ForAll(retry => retry(error)),
            Replay.Pure or Replay.Idempotent => !StorageReason.IsCancelled(error) && RetryWhen.Match(
                Some: retry => !StorageReason.IsPermanentError(error) && retry(error),
                None: () => StorageReason.All(error, static reason => reason.IsTransient)),
        };
}
