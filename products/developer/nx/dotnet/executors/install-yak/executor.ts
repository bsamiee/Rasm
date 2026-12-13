import { homedir } from 'node:os';
import { basename, dirname, extname, isAbsolute, join, resolve } from 'node:path';
import { env, platform } from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Effect, FileSystem, PathFilter, Predicate, Schema, String } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const APPLICATION_SUPPORT = join('Library', 'Application Support');
const MANIFEST = 'manifest.yml';

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.Struct({ name: Schema.String.check(Schema.isPattern(/^[A-Za-z0-9_-]+$/u)) });
const decodeHost = Schema.decodeUnknownEffect(Schema.Literals(['darwin', 'win32']));

// --- [COMPOSITION] ---------------------------------------------------------------------

const installYak = executor(
    Schema.Struct({
        name: Schema.NonEmptyString.annotate({ description: 'Name of the Rhino package being installed' }),
    }).annotate({
        description: 'Installs the built Rhino Yak archive on macOS or Windows through the Rhino Package Manager',
    }),
    function* ({ name, __unparsed__ }, { files, root }) {
        const host = yield* decodeHost(platform).pipe(Effect.mapError(() => new Cause.IllegalArgumentError(`Yak packages install on darwin or win32, not ${platform}`)));
        const [archive] = yield* files.pipe(
            Effect.map(Array.filter((file) => extname(file) === '.yak' && !basename(file).startsWith('.'))),
            Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: 'built Yak archive' }, name)),
        );
        const command = ['yak', 'install', `./${basename(archive)}`, ...__unparsed__] as const;
        const absolute = resolve(root, archive);
        const cwd = dirname(absolute);
        yield* {
            darwin: Effect.gen(function* () {
                const fs = yield* FileSystem.FileSystem;
                const home = yield* fs.makeTempDirectoryScoped();
                const support = join(home, APPLICATION_SUPPORT);
                const { name: packageName } = yield* ZipArchive.read(absolute, MANIFEST).pipe(
                    Effect.flatMap((bytes) => Effect.fromResult(Yaml.parse(new TextDecoder().decode(bytes)))),
                    Effect.flatMap(Schema.decodeUnknownEffect(Manifest)),
                );
                yield* fs.makeDirectory(support, { recursive: true });
                yield* run(command, { cwd, env: { HOME: home, CFFIXED_USER_HOME: home } });
                const [marker] = yield* fs
                    .glob(PathFilter.select(`**/${packageName}/manifest.txt`), { root: support })
                    .pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: 'installed Rhino package' }, packageName)));
                const folder = dirname(marker);
                const version = yield* fs.readFileString(join(support, marker)).pipe(
                    Effect.map(String.trim),
                    Effect.filterOrFail(
                        (value) => /^[A-Za-z0-9][A-Za-z0-9.+-]*$/u.test(value),
                        () => new Cause.IllegalArgumentError(`Invalid active version in ${marker}`),
                    ),
                );
                yield* fs.stat(join(support, folder, version, MANIFEST));
                const fixedHome = env['CFFIXED_USER_HOME'];
                const live = join(fixedHome !== undefined && isAbsolute(fixedHome) ? fixedHome : homedir(), APPLICATION_SUPPORT, dirname(folder));
                const [existing, ...duplicates] = yield* fs.readDirectory(live).pipe(
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
                    Effect.map(Array.filter((entry) => entry.toLowerCase() === packageName.toLowerCase())),
                );
                yield* install([[join(support, folder), join(live, existing ?? packageName)], ...duplicates.map((entry) => [undefined, join(live, entry)] as const)]);
            }),
            win32: run(command, { cwd }),
        }[host];
        yield* Console.log(`installed: ${archive}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installYak };
