import { versionActions } from '@rasm/nx/versioning';
import { Cause, Effect, Option } from 'effect';
import { routed } from '#/host-packages';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hosted = (text: string, at: string) =>
    Effect.flatMap(
        routed(at, text),
        Effect.fromOption(() => new Cause.UnknownError(text, `${at} is no host manifest`)),
    );

const stated = (text: string, at: string) => Effect.flatMap(hosted(text, at), ({ fields }) => Effect.fromOption(Option.fromUndefinedOr(fields.version), () => new Cause.UnknownError(at, `${at} states no version`)));

const restated = Effect.fnUntraced(function* (before: string, version: string, at: string) {
    const { host } = yield* hosted(before, at);
    const writer = yield* Effect.mapError(Effect.fromNullishOr(host.write), (cause) => new Cause.UnknownError(cause, `${at} takes its version from its build, not from nx release`));
    const text = yield* writer(before, version, at);
    const written = Option.flatMap(yield* host.read(text, at), (fields) => Option.fromUndefinedOr(fields.version));
    return Option.contains(written, version) ? text : yield* new Cause.UnknownError(written, `Cannot update ${at}: its version resolves to ${Option.getOrElse(written, () => 'nothing')} instead of ${version}`);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class HostVersionActions extends versionActions({ read: stated, write: restated }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export default HostVersionActions;
