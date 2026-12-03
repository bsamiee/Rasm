import { extname } from 'node:path';
import { spawned } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/versioning';
import { type Array, Cause, Effect, Schema, Stream } from 'effect';
import { analyzer } from '#/xcode-project';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHORT_VERSION = 'CFBundleShortVersionString';

// --- [MODELS] --------------------------------------------------------------------------

const ProjectVersion = Schema.fromJsonString(Schema.Struct({ version: Schema.optionalKey(Schema.String), project: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const spawnWithInput = (argv: Array.NonEmptyReadonlyArray<string>, input: string) => spawned(argv, { stdin: Stream.encodeText(Stream.make(input)) });

const readVersion = (text: string, marketing: readonly string[]) => Effect.flatMap(analyzer, (core) => spawnWithInput([core, 'version', ...marketing], text)).pipe(Effect.flatMap(Schema.decodeEffect(ProjectVersion)));

// --- [COMPOSITION] ---------------------------------------------------------------------

class AppleVersionActions extends versionActions({
    read: Effect.fnUntraced(
        function* (text: string, at: string) {
            return extname(at) === '.plist' ? (yield* spawnWithInput(['plutil', '-extract', SHORT_VERSION, 'raw', '-o', '-', '-'], text)).trim() : yield* Effect.mapError(Effect.fromNullishOr((yield* readVersion(text, [])).version), (cause) => new Cause.UnknownError(cause, 'it states no MARKETING_VERSION'));
        },
        (effect, _, at) => Effect.mapError(effect, (cause) => new Cause.UnknownError(cause, `Cannot read the version of ${at}`)),
    ),
    write: Effect.fnUntraced(
        function* (text: string, version: string, at: string) {
            return extname(at) === '.plist' ? yield* spawnWithInput(['plutil', '-replace', SHORT_VERSION, '-string', version, '-o', '-', '-'], text) : (yield* readVersion(text, ['--marketing-version', version])).project;
        },
        (effect, _, __, at) => Effect.mapError(effect, (cause) => new Cause.UnknownError(cause, `Cannot update ${at}`)),
    ),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export default AppleVersionActions;
