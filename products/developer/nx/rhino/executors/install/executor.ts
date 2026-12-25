import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Config, Console, DateTime, Effect, FileSystem, flow, Option, PathFilter, Schema, String } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const RHINO_PLUGINS = PathFilter.select('**/*.rhp');

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const installYak = executor(Schema.Struct({}).annotate({ description: 'Installs the built Rhino Yak archive on macOS or Windows through the Rhino Package Manager' }), function* ({ __unparsed__ }, { files, project, root }) {
    const fs = yield* FileSystem.FileSystem;
    const archive = yield* NxError.single(yield* files, 'built Yak archive', project.name);
    const absolute = resolve(root, archive);
    const stage = yield* fs.makeTempDirectoryScoped();
    const [installed, base] = yield* platform === 'win32'
        ? runProcess(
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
              { env: { NX_YAK_STAGE: stage, NX_YAK_ARCHIVE: absolute, NX_YAK_ALL_USERS: __unparsed__.includes('--all-users') ? '1' : '0' } },
          ).pipe(Effect.map(({ stdout }) => ['*/*/manifest.yml', String.trim(stdout)] as const))
        : Effect.gen(function* () {
              yield* fs.makeDirectory(join(stage, 'Library/Application Support'), { recursive: true });
              yield* runProcess(['yak', 'install', absolute, ...__unparsed__], { env: { HOME: stage, CFFIXED_USER_HOME: stage } });
              return ['Library/Application Support/McNeel/Rhinoceros/packages/*/*/*/manifest.yml', yield* Config.String('CFFIXED_USER_HOME').pipe(Config.option, Config.map(flow(Option.filter(isAbsolute), Option.getOrElse(homedir))))] as const;
          });
    const folder = dirname(dirname(yield* NxError.single(yield* fs.glob(installed, { root: stage }), 'installed Rhino package', project.name)));
    const staged = join(stage, folder);
    const live = join(base, dirname(folder));
    const name = basename(folder);
    const now = yield* DateTime.nowAsDate;
    yield* Effect.forEach(yield* fs.glob(RHINO_PLUGINS, { root: staged }), (file) => fs.utimes(join(staged, file), now, now), { concurrency: 'unbounded', discard: true });
    const [destination = name, ...duplicates] = (yield* NxWorkspace.listOptional(live)).filter((entry) => entry.toLowerCase() === name.toLowerCase());
    yield* install([[staged, join(live, destination)], ...duplicates.map((entry) => [undefined, join(live, entry)] as const)]);
    yield* Console.log(`installed: ${archive}`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { installYak };
