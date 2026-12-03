import { extname } from 'node:path';
import { spawn } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/versioning';
import { type Array, Cause, Effect, Schema, Stream } from 'effect';
import { analyzer } from '#/xcode-project';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHORT_VERSION = 'CFBundleShortVersionString';

// --- [MODELS] --------------------------------------------------------------------------

const ProjectVersion = Schema.fromJsonString(Schema.Struct({ version: Schema.optionalKey(Schema.String), project: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const spawnWithInput = (argv: Array.NonEmptyReadonlyArray<string>, input: string) => spawn(argv, { stdin: Stream.encodeText(Stream.make(input)) });

const readVersion = (text: string, marketing: readonly string[]) => Effect.flatMap(analyzer, (core) => spawnWithInput([core, 'version', ...marketing], text)).pipe(Effect.flatMap(Schema.decodeEffect(ProjectVersion)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppleVersionActions = versionActions(import.meta.url, {
    read: Effect.fnUntraced(
        function* ({ text, file }) {
            const currentVersion =
                extname(file) === '.plist' ? (yield* spawnWithInput(['plutil', '-extract', SHORT_VERSION, 'raw', '-o', '-', '-'], text)).trim() : yield* Effect.mapError(Effect.fromNullishOr((yield* readVersion(text, [])).version), (cause) => new Cause.UnknownError(cause, 'it states no MARKETING_VERSION'));
            return { currentVersion };
        },
        (effect, { file }) => Effect.mapError(effect, (cause) => new Cause.UnknownError(cause, `Cannot read the version of ${file}`)),
    ),
    write: Effect.fnUntraced(
        function* ({ text, file }, version) {
            return { [file]: extname(file) === '.plist' ? yield* spawnWithInput(['plutil', '-replace', SHORT_VERSION, '-string', version, '-o', '-', '-'], text) : (yield* readVersion(text, ['--marketing-version', version])).project };
        },
        (effect, { file }) => Effect.mapError(effect, (cause) => new Cause.UnknownError(cause, `Cannot update ${file}`)),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default AppleVersionActions;
