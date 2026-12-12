import { Array, Effect, Function, type Record } from 'effect';
import { NxError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuseStale = <E, R>({ artifact, rebuild, files, recorded, digest }: { readonly artifact: string; readonly rebuild: string; readonly files: readonly string[]; readonly recorded: Record.ReadonlyRecord<string, string>; readonly digest: (file: string) => Effect.Effect<string | null, E, R> }) =>
    Effect.filter(files, (file) => Effect.match(digest(file), { onFailure: Function.constTrue, onSuccess: (current) => current !== recorded[file] }), { concurrency: 'unbounded' }).pipe(
        Effect.flatMap(Array.match({ onEmpty: () => Effect.void, onNonEmpty: (changed) => Effect.fail(NxError.of({ _tag: 'Stale', changed, rebuild }, artifact)) })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { refuseStale };
