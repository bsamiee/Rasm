import { extname } from 'node:path';
import { versionActions } from '@rasm/nx/release';
import { spawned } from '@rasm/nx/runtime';
import { type Array, Cause, Effect, Schema, Stream } from 'effect';
import { analyzer } from '#/targets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHORT_VERSION = 'CFBundleShortVersionString';

// --- [MODELS] --------------------------------------------------------------------------

const Versioned = Schema.fromJsonString(Schema.Struct({ version: Schema.NullOr(Schema.String), project: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const piped = (argv: Array.NonEmptyReadonlyArray<string>, input: string) => spawned(argv, { stdin: Stream.encodeText(Stream.make(input)) });

const versioned = (text: string, marketing: readonly string[]) => Effect.flatMap(analyzer, (core) => piped([core, 'version', ...marketing], text)).pipe(Effect.flatMap(Schema.decodeEffect(Versioned)));

const stated = Effect.fnUntraced(
    function* (text: string, at: string) {
        return extname(at) === '.plist' ? (yield* piped(['plutil', '-extract', SHORT_VERSION, 'raw', '-o', '-', '-'], text)).trim() : yield* Effect.mapError(Effect.fromNullishOr((yield* versioned(text, [])).version), (cause) => new Cause.UnknownError(cause, 'it states no MARKETING_VERSION'));
    },
    (effect, _, at) => Effect.catchCause(effect, (cause) => new Cause.UnknownError(Cause.squash(cause), `Cannot read the version of ${at}`)),
);

const restated = Effect.fnUntraced(
    function* (text: string, version: string, at: string) {
        return extname(at) === '.plist' ? yield* piped(['plutil', '-replace', SHORT_VERSION, '-string', version, '-o', '-', '-'], text) : (yield* versioned(text, ['--marketing-version', version])).project;
    },
    (effect, _, __, at) => Effect.catchCause(effect, (cause) => new Cause.UnknownError(Cause.squash(cause), `Cannot update ${at}`)),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

class AppleVersionActions extends versionActions({ read: stated, write: restated }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export default AppleVersionActions;
