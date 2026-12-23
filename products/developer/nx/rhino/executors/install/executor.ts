import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Console, DateTime, Effect, FileSystem, flow, Option, PathFilter, Predicate, Schema, String, UndefinedOr } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const APPLICATION_SUPPORT = join('Library', 'Application Support');
const MANIFEST = 'manifest.yml';
const ACTIVE_VERSION = 'manifest.txt';
const RHINO_PLUGINS = PathFilter.select('**/*.rhp');
const GH2_COMPLIANCE_CACHES = ['RhinoPluginExclude.txt', 'RhinoPluginInclude.txt'] as const;
const NEWLINE = /\r?\n/v;

// --- [TYPES] ---------------------------------------------------------------------------

const decodeManifest = Schema.decodeUnknownEffect(Schema.Struct({ name: Schema.String.check(Schema.isPattern(/^[\w\-]+$/v)) }));
const decodeVersion = Schema.decodeEffect(Schema.Trim.check(Schema.isPattern(/^[0-9A-Za-z][+\-.0-9A-Za-z]*$/v)));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    const [versionFile, live, liveHome] = yield* host === 'win32'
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
              Effect.map((directory) => [join(stage, packageName, ACTIVE_VERSION), directory, undefined] as const),
          )
        : Effect.gen(function* () {
              const support = join(stage, APPLICATION_SUPPORT);
              yield* fs.makeDirectory(support, { recursive: true });
              yield* run(['yak', 'install', `./${basename(archive)}`, ...__unparsed__], { cwd: dirname(absolute), env: { HOME: stage, CFFIXED_USER_HOME: stage } });
              const [marker] = yield* fs
                  .glob(`**/${packageName}/${ACTIVE_VERSION}`, { root: support })
                  .pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: 'installed Rhino package' }, packageName)));
              const home = yield* Config.String('CFFIXED_USER_HOME').pipe(Config.option, Config.map(flow(Option.filter(isAbsolute), Option.getOrElse(homedir))));
              return [join(support, marker), join(home, APPLICATION_SUPPORT, dirname(dirname(marker))), home] as const;
          });
    const staged = dirname(versionFile);
    const version = yield* fs.readFileString(versionFile).pipe(Effect.flatMap(decodeVersion));
    yield* fs.stat(join(staged, version, MANIFEST));
    const matching = (yield* NxWorkspace.list(live)).filter((entry) => entry.toLowerCase() === packageName.toLowerCase());
    const destination = matching.find((entry) => entry === packageName) ?? matching[0] ?? packageName;
    yield* install([[staged, join(live, destination)], ...matching.filter((entry) => entry !== destination).map((entry) => [undefined, join(live, entry)] as const)]);
    yield* UndefinedOr.match(liveHome, {
        onUndefined: () => Effect.void,
        onDefined: Effect.fnUntraced(function* (home) {
            const installedDir = join(live, destination, version);
            const rhps = (yield* fs.glob(RHINO_PLUGINS, { root: installedDir })).map((file) => join(installedDir, file));
            yield* Array.match(rhps, {
                onEmpty: () => Effect.void,
                onNonEmpty: Effect.fnUntraced(function* (found) {
                    const now = yield* DateTime.nowAsDate;
                    const resolved = yield* Effect.forEach(found, (rhp) => Effect.andThen(fs.utimes(rhp, now, now), fs.realPath(rhp)), { concurrency: 'unbounded' });
                    const prefixes = Array.dedupe([...found, ...resolved].map((at) => `${at.toLowerCase()} (`));
                    yield* Effect.forEach(
                        GH2_COMPLIANCE_CACHES,
                        (cache) => {
                            const cacheFile = join(home, APPLICATION_SUPPORT, 'Grasshopper2', 'Settings', cache);
                            return NxWorkspace.read(cacheFile).pipe(
                                Effect.flatMap(
                                    Option.match({
                                        onNone: () => Effect.void,
                                        onSome: (text) => {
                                            const lines = text.split(NEWLINE);
                                            const kept = lines.filter((line) => !prefixes.some((prefix) => line.toLowerCase().startsWith(prefix)));
                                            return kept.length === lines.length ? Effect.void : fs.writeFileString(cacheFile, kept.join(text.includes('\r\n') ? '\r\n' : '\n'));
                                        },
                                    }),
                                ),
                            );
                        },
                        { concurrency: 'unbounded', discard: true },
                    );
                }),
            });
        }),
    });
    yield* Console.log(`installed: ${archive}`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { installYak };
