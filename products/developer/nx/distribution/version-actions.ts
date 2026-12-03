import { versionActions } from '@rasm/nx/versioning';
import { Cause, Effect, Option } from 'effect';
import { route } from '#/host-packages';

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (text: string, at: string) =>
    route(text, at).pipe(Effect.map(Option.flatMap(({ version, host: { write } }) => Option.all({ version: Option.fromUndefinedOr(version), write: Option.fromUndefinedOr(write) }))), Effect.flatMap(Effect.fromOption(() => new Cause.UnknownError(text, `${at} is no host manifest stating a version nx release writes`))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const HostVersionActions = versionActions(import.meta.url, {
    read: ({ text, file }) => Effect.map(locate(text, file), ({ version: currentVersion }) => ({ currentVersion })),
    write: Effect.fnUntraced(function* ({ text, file }, next) {
        const { write } = yield* locate(text, file);
        const written = yield* write(text, next, file);
        const { version } = yield* locate(written, file);
        return version === next ? { [file]: written } : yield* new Cause.UnknownError(version, `Cannot update ${file}: its version resolves to ${version} instead of ${next}`);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default HostVersionActions;
