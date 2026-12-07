import { homedir } from 'node:os';
import { platform } from 'node:process';
import { type Array, Cause, Config, Effect, Match, Path, Schema, SemVer } from 'effect';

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

class Manifest extends Schema.Opaque<Manifest>()(
    Schema.Struct({
        manifestVersion: Schema.Literals([4, 5, 6]),
        id: Schema.NonEmptyString,
        name: Schema.NonEmptyString,
        version: Version,
        main: Schema.optionalKey(Schema.String),
        host: Schema.Union([HostSpec, Schema.NonEmptyArray(HostSpec)]),
    }),
) {}

const ManifestJson = Schema.fromJsonString(Manifest);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostsOf = (manifest: Manifest): Array.NonEmptyReadonlyArray<HostSpec> => ('app' in manifest.host ? [manifest.host] : manifest.host);

const adobeFolder = Effect.flatMap(Path.Path, (path) =>
    Match.value(platform).pipe(
        Match.when('darwin', () => Effect.succeed(path.join(homedir(), 'Library', 'Application Support', 'Adobe'))),
        Match.when('win32', () => Effect.map(Config.String('APPDATA'), (appData) => path.join(appData, 'Adobe'))),
        Match.orElse(() => Effect.fail(new Cause.NoSuchElementError(`${platform} holds no per-user Adobe folder`))),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

type Uxp = { readonly Manifest: Manifest };

const Uxp = {
    MANIFEST_FILE,
    ARCHIVE_EXT,
    PLATFORMS,
    Manifest,
    ManifestJson,
    hostsOf,
    adobeFolder,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uxp };
