import { versionActions } from '@rasm/nx/versioning';
import { Cause, Effect, Option, Struct } from 'effect';
import { route } from '#/host-packages';

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (text: string, at: string) =>
    route(text, at).pipe(Effect.map(Option.flatMap(({ version, host: { write } }) => Option.all({ version: Option.fromUndefinedOr(version), write: Option.fromUndefinedOr(write) }))), Effect.flatMap(Effect.fromOption(() => new Cause.UnknownError(text, `${at} is no host manifest stating a version nx release writes`))));

// --- [COMPOSITION] ---------------------------------------------------------------------

class HostVersionActions extends versionActions({
    read: (text, at) => Effect.map(locate(text, at), Struct.get('version')),
    write: Effect.fnUntraced(function* (before, next, at) {
        const { write } = yield* locate(before, at);
        const text = yield* write(before, next, at);
        const { version } = yield* locate(text, at);
        return version === next ? text : yield* new Cause.UnknownError(version, `Cannot update ${at}: its version resolves to ${version} instead of ${next}`);
    }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export default HostVersionActions;
