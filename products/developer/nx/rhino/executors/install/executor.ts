import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Console, Effect, FileSystem, flow, Option, Predicate, Schema, String } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const APPLICATION_SUPPORT = join('Library', 'Application Support');
const MANIFEST = 'manifest.yml';
const ACTIVE_VERSION = 'manifest.txt';

// --- [MODELS] --------------------------------------------------------------------------

const decodeManifest = Schema.decodeUnknownEffect(Schema.Struct({ name: Schema.String.check(Schema.isPattern(/^[\w\-]+$/v)) }));
const decodeVersion = Schema.decodeEffect(Schema.Trim.check(Schema.isPattern(/^[0-9A-Za-z][+\-.0-9A-Za-z]*$/v)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const installYak = executor(Schema.Struct({ name: Schema.NonEmptyString.annotate({ description: 'Name of the Rhino package being installed' }) }).annotate({ description: 'Installs the built Rhino Yak archive on macOS or Windows through the Rhino Package Manager' }), function* ({ name, __unparsed__ }, { files, root }) {
    const host = platform === 'darwin' || platform === 'win32' ? platform : yield* new Cause.IllegalArgumentError(`Yak packages install on darwin or win32, not ${platform}`);
    const distribution = host === 'darwin' ? '-mac.yak' : '-win.yak';
    const [archive] = yield* files.pipe(
        Effect.map((outputs) => {
            const visible = outputs.filter((file) => !basename(file).startsWith('.'));
            const native = visible.filter((file) => file.endsWith(distribution));
            return Array.isReadonlyArrayNonEmpty(native) ? native : visible.filter((file) => file.endsWith('-any.yak'));
        }),
        Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: 'built Yak archive' }, name)),
    );
    const fs = yield* FileSystem.FileSystem;
    const absolute = resolve(root, archive);
    const { name: packageName } = yield* ZipArchive.read(absolute, MANIFEST).pipe(
        Effect.flatMap((bytes) => Effect.fromResult(Yaml.parse(new TextDecoder().decode(bytes)))),
        Effect.flatMap(decodeManifest),
    );
    const stage = yield* fs.makeTempDirectoryScoped();
    const [staged, live] = yield* host === 'win32'
        ? run(
              [
                  'pwsh',
                  '-NoProfile',
                  '-NonInteractive',
                  '-Command',
                  `
$ErrorActionPreference = 'Stop'
$bin = Split-Path -LiteralPath (Get-Command yak.exe -CommandType Application).Source
Add-Type -LiteralPath (Join-Path $bin 'Yak.Core.dll')
$client = [Yak.YakClient]::new([System.Net.Http.Headers.ProductHeaderValue]::new('yak'))
$client.PackageFolder = $env:NX_YAK_STAGE
$client.Install($env:NX_YAK_ARCHIVE)
if ($env:NX_YAK_ALL_USERS -eq '1') { [Yak.Folders]::DefaultMachinePackageFolder } else { [Yak.Folders]::DefaultPackageFolder }
`,
              ],
              { cwd: dirname(absolute), env: { NX_YAK_STAGE: stage, NX_YAK_ARCHIVE: absolute, NX_YAK_ALL_USERS: __unparsed__.includes('--all-users') ? '1' : '0' } },
          ).pipe(
              Effect.map(({ stdout }) => String.trim(stdout)),
              Effect.filterOrFail(isAbsolute, (path) => new Cause.IllegalArgumentError(`Yak returned no absolute package directory: ${path}`)),
              Effect.map((directory) => [join(stage, packageName), directory] as const),
          )
        : Effect.gen(function* () {
              const support = join(stage, APPLICATION_SUPPORT);
              yield* fs.makeDirectory(support, { recursive: true });
              yield* run(['yak', 'install', `./${basename(archive)}`, ...__unparsed__], { cwd: dirname(absolute), env: { HOME: stage, CFFIXED_USER_HOME: stage } });
              const [marker] = yield* fs
                  .glob(`**/${packageName}/${ACTIVE_VERSION}`, { root: support })
                  .pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: 'installed Rhino package' }, packageName)));
              const folder = dirname(marker);
              const liveHome = yield* Config.String('CFFIXED_USER_HOME').pipe(Config.option, Config.map(flow(Option.filter(isAbsolute), Option.getOrElse(homedir))));
              return [join(support, folder), join(liveHome, APPLICATION_SUPPORT, dirname(folder))] as const;
          });
    const version = yield* fs.readFileString(join(staged, ACTIVE_VERSION)).pipe(Effect.flatMap(decodeVersion));
    yield* fs.stat(join(staged, version, MANIFEST));
    const matching = (yield* NxWorkspace.list(live)).filter((entry) => entry.toLowerCase() === packageName.toLowerCase());
    const destination = matching.find((entry) => entry === packageName) ?? matching[0] ?? packageName;
    yield* install([[staged, join(live, destination)], ...matching.filter((entry) => entry !== destination).map((entry) => [undefined, join(live, entry)] as const)]);
    yield* Console.log(`installed: ${archive}`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { installYak };
