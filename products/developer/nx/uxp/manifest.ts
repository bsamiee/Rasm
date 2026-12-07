import { homedir } from 'node:os';
import { platform } from 'node:process';
import { type Array, Cause, Config, Effect, Path, Schema, SemVer } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_FILE = 'manifest.json';
const ARCHIVE_EXT = '.ccx';
const PLATFORMS = ['darwin', 'win32'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Version = Schema.SemVerFromString.check(Schema.makeFilter((version) => !(SemVer.isPrerelease(version) || SemVer.hasBuild(version)), { expected: 'major.minor.patch' }));

class HostSpec extends Schema.Opaque<HostSpec>()(
    Schema.Struct({
        app: Schema.NonEmptyString,
        minVersion: Version,
        maxVersion: Schema.optionalKey(Version),
    }),
) {}

const ManifestObject = Schema.Struct({
    manifestVersion: Schema.Literals([4, 5, 6]),
    id: Schema.NonEmptyString,
    name: Schema.NonEmptyString,
    version: Version,
    main: Schema.optionalKey(Schema.String),
    host: Schema.Union([HostSpec, Schema.NonEmptyArray(HostSpec)]),
});

const Manifest = Schema.fromJsonString(ManifestObject);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostsOf = (manifest: typeof Manifest.Type): Array.NonEmptyReadonlyArray<HostSpec> => ('app' in manifest.host ? [manifest.host] : manifest.host);

const adobeFolder = Effect.gen(function* () {
    const path = yield* Path.Path;
    if (platform === 'darwin') {
        return path.join(homedir(), 'Library', 'Application Support', 'Adobe');
    }
    if (platform === 'win32') {
        return path.join(yield* Config.String('APPDATA'), 'Adobe');
    }
    return yield* new Cause.NoSuchElementError(`${platform} holds no per-user Adobe folder`);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Uxp = {
    MANIFEST_FILE,
    ARCHIVE_EXT,
    PLATFORMS,
    Manifest,
    ManifestObject,
    hostsOf,
    adobeFolder,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uxp };
