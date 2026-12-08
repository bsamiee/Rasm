import { posix } from 'node:path';
import { escapeGlob, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Effect, Option, Order, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLAYWRIGHT_CONFIG_GLOB = '**/playwright.config.{js,mjs,ts,cjs,mts,cts}';
const NX_RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/u;
const NX_COMMAND = /(?:^|\s)nx(?:@\S+)?\s/u;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.String),
        ...Struct.Record(['testTargetName', 'packTargetName', 'buildTargetName', 'cleanTargetName'], Schema.optionalKey(Schema.NonEmptyString)),
    }),
) {}

const PackageManifest = Schema.Struct({
    dependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    devDependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

class Target extends Schema.Opaque<Target>()(Schema.Struct({ project: Schema.String, target: Schema.String })) {}

class Suite extends Schema.Opaque<Suite>()(
    Schema.Struct({
        name: Schema.String,
        outputDir: Schema.String,
        testDir: Schema.String,
        default: Schema.Boolean,
        closure: Schema.Array(Schema.String),
        files: Schema.Array(Schema.String),
    }),
) {}

const Reply = Schema.Struct({
    environment: Schema.Array(Schema.String),
    scripts: Schema.Array(Schema.String),
    routes: Schema.Array(Schema.String),
    reported: Schema.Array(Schema.String),
    hasWebServer: Schema.Boolean,
    commands: Schema.Array(Schema.String),
    suites: Schema.Array(Suite),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isUnder = (at: string, folder: string): boolean => paths.isContained(posix.relative(folder, at));

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: PLAYWRIGHT_CONFIG_GLOB,
    technology: 'playwright',
    options: Options,
    nodes: (_missed, { options, workspaceRoot, configFiles, exec, targetName, isProject, input, relativize, readJson, resolveOutput, unregistered, platformInput }) => {
        const [registered, unregisteredConfigs] = Array.partition(configFiles, (at) => (isProject(posix.dirname(at)) ? Result.succeed(at) : Result.fail(at)));
        const firstProjectConfig = Array.isReadonlyArrayNonEmpty(registered) ? Array.min(registered, Order.String) : undefined;
        return (file: string) => {
            const home = posix.dirname(file);
            return isProject(home)
                ? Effect.gen(function* () {
                      const manifest = posix.join(home, 'package.json');
                      const declaredPackages = Option.match(readJson(manifest, PackageManifest), {
                          onNone: Array.empty<string>,
                          onSome: ({ dependencies, devDependencies }) => Record.keys({ ...dependencies, ...devDependencies }),
                      });
                      const outputTemplate = Option.fromUndefinedOr(options.outputPath).pipe(
                          Option.map((raw) => normalizePath(raw).replace(/^(?:\{workspaceRoot\}\/+|\/+)/u, '')),
                          Option.filter(String.isNonEmpty),
                          Option.getOrUndefined,
                      );
                      const resolvedOutput = UndefinedOr.map(outputTemplate, (template) => resolveOutput(template, home));
                      const resolved = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: Reply, source: { workspaceRoot, file }, task: { ...(resolvedOutput !== undefined && { outputPath: resolvedOutput }) }, fresh: true });
                      const scripts = resolved.scripts.map(relativize).filter(paths.isContained);
                      const loadedWithScripts = Array.dedupe([...resolved.loaded, ...scripts]);
                      const { packages, installed } = evaluate.findPackages({ workspaceRoot, file, specifiers: ['@playwright/test', ...declaredPackages], loaded: loadedWithScripts });
                      const [tasks, unparsed] = Array.partition(resolved.commands, (command) => Result.mapError(Schema.decodeUnknownResult(Target)(NX_RUN.exec(command)?.groups), () => command));
                      const testName = targetName('test');
                      const packName = targetName('pack');
                      const buildName = targetName('build');
                      const warnings = unparsed.filter((command) => NX_COMMAND.test(command)).map((command) => `${file}: webServer command "${command}" names no Nx task, so ${testName} waits for none`);
                      const suites = resolved.suites.map((suite) => ({
                          ...suite,
                          testDir: relativize(suite.testDir),
                          outputDir: relativize(suite.outputDir),
                          files: suite.files.map(relativize).filter(paths.isContained),
                      }));
                      const testDirs = Array.dedupe(suites.map(Struct.get('testDir')).filter(paths.isContained));
                      const scanned = testDirs.map((dir) => posix.join(escapeGlob(dir), '**/*'));
                      const outsideTestDirs = testDirs.filter((dir) => !isUnder(dir, home)).map((dir) => posix.join('{workspaceRoot}', escapeGlob(dir), '**/*'));
                      const reported = Array.dedupe(resolved.reported.map(relativize).filter(paths.isContained));
                      const to = posix.relative(home, resolvedOutput ?? home);
                      const resolvedFolders = resolvedOutput === undefined ? [] : ['test-results', ...resolved.routes].map((leaf) => posix.join(resolvedOutput, leaf));
                      const outputFolders = outputTemplate === undefined ? [] : ['test-results', ...resolved.routes].map((leaf) => posix.join(outputTemplate, leaf));
                      const apart = (at: string): boolean => !resolvedFolders.some((folder) => isUnder(at, folder));
                      const packed = suites.filter(({ files, outputDir }) => files.length > 0 && resolvedOutput !== undefined && isUnder(outputDir, resolvedOutput) && apart(outputDir));
                      const reached = new Set(packed.flatMap(Struct.get('closure')));
                      const tested = packed.length > 0 ? suites.filter(({ name, default: selectable, files }) => selectable && files.length > 0 && !reached.has(name)) : suites;
                      const testedClosure = new Set(tested.flatMap(Struct.get('closure')));
                      const packedFiles = new Set(suites.filter(({ name }) => reached.has(name)).flatMap(Struct.get('files')));
                      const testedFiles = new Set(suites.filter(({ name }) => testedClosure.has(name)).flatMap(Struct.get('files')));
                      const command = (chosen: readonly Suite[], ...flags: readonly string[]) => ['playwright', 'test', '--forbid-only', ...(packed.length > 0 ? chosen.map(({ name }) => `--project=${name}`) : []), ...flags];
                      const configInput = yield* evaluate.configInputs({
                          workspaceRoot,
                          root: home,
                          input: input(home),
                          loaded: loadedWithScripts,
                          packages,
                      });
                      const sharedDependsOn: NonNullable<TargetConfiguration['dependsOn']> = [
                          ...configInput.dependsOn,
                          `^${buildName}`,
                          ...Record.collect(Array.groupBy(tasks, Struct.get('target')), (target, rows) => ({ projects: Array.dedupe(rows.map(Struct.get('project'))).toSorted(Order.String), target, waitFor: 'ready' as const })),
                      ];
                      const envInputs = Array.dedupe([...resolved.environment.filter((name) => name !== 'CI'), ...(resolved.hasWebServer ? ['HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'no_proxy', 'all_proxy', 'NODE_EXTRA_CA_CERTS'] : [])]).map((name) => ({ env: name }));
                      const sharedInputs: NonNullable<TargetConfiguration['inputs']> = ['default', ...outsideTestDirs, ...configInput.inputs, ...envInputs];
                      const help = { command: `${exec()} playwright test --help`, example: { args: ['--project', '<name>'] } };
                      const targets = [
                          ...(tested.length > 0
                              ? [
                                    {
                                        verb: 'test',
                                        target: {
                                            executor: 'nx:run-commands',
                                            options: {
                                                command: command(tested, ...(resolvedOutput === undefined ? [] : [`--output=${posix.join(to, 'test-results')}`])),
                                                cwd: home,
                                                ...(resolved.routes.length > 0 && { env: Record.fromIterableWith(resolved.routes, (name) => [`PLAYWRIGHT_${name.toUpperCase()}_OUTPUT_DIR`, posix.join(to, name)]) }),
                                            },
                                            dependsOn: sharedDependsOn,
                                            cache: true,
                                            inputs: [...sharedInputs, ...[...packedFiles.difference(testedFiles)].map((at) => `!${posix.join('{workspaceRoot}', escapeGlob(at))}`)],
                                            outputs: Array.dedupe([...outputFolders, ...(resolvedOutput === undefined ? tested.map(Struct.get('outputDir')).filter(paths.isContained).map(escapeGlob) : []), ...reported.filter(apart).map(escapeGlob)]).map((at) => posix.join('{workspaceRoot}', at)),
                                            metadata: {
                                                description: `Runs every Playwright project a run without --project selects and ${packName} does not run, with the projects each depends on and its teardown, after builds of dependencies and once each reused webServer task is ready`,
                                                help,
                                            },
                                        } satisfies TargetConfiguration,
                                    },
                                ]
                              : []),
                          ...(packed.length > 0
                              ? [
                                    {
                                        verb: 'pack',
                                        target: {
                                            executor: 'nx:run-commands',
                                            options: { command: command(packed, '--reporter=list'), cwd: home },
                                            dependsOn: sharedDependsOn,
                                            cache: true,
                                            inputs: [...sharedInputs, platformInput, ...[...testedFiles.difference(packedFiles)].map((at) => `!${posix.join('{workspaceRoot}', escapeGlob(at))}`)],
                                            outputs: Array.dedupe(
                                                suites
                                                    .filter(({ name }) => reached.has(name))
                                                    .map(Struct.get('outputDir'))
                                                    .filter(paths.isContained)
                                                    .map((outputDir) => posix.join('{workspaceRoot}', escapeGlob(outputDir))),
                                            ),
                                            metadata: {
                                                description: `Writes files of Playwright projects ${packed.map(({ name }) => name).join(', ')} into their outputDir, which playwright test empties first, with the projects each depends on and its teardown`,
                                                help,
                                            },
                                        } satisfies TargetConfiguration,
                                    },
                                ]
                              : []),
                      ];
                      const earlierManifests = configFiles.flatMap((at) => (Order.String(at, file) < 0 ? [escapeGlob(posix.join(posix.dirname(at), 'project.json')), escapeGlob(posix.join(posix.dirname(at), 'package.json'))] : []));
                      return {
                          projects: {
                              [home]: {
                                  ...(targets.length > 0 && { targets }),
                                  ...(file === firstProjectConfig && {
                                      clean: {
                                          cacheCommands: [{ command: Array.make('playwright', 'clear-cache'), cwd: home }],
                                          metadata: {
                                              description: 'Under configuration cache, empties the Playwright transform cache every config shares',
                                              help: { command: `${exec()} playwright clear-cache --help`, example: { args: ['--config', '<file>'] } },
                                          },
                                      },
                                  }),
                              },
                          },
                          sources: Array.dedupe([...resolved.loaded, ...configInput.tsconfigs, manifest, posix.join(home, 'project.json'), ...(unregisteredConfigs.some((at) => Order.String(at, file) < 0) ? paths.WORKSPACE_MANIFESTS : [])]).map(escapeGlob),
                          listings: Array.dedupe([...scanned, PLAYWRIGHT_CONFIG_GLOB, ...earlierManifests]),
                          installed,
                          environment: resolved.environment,
                          warnings,
                      };
                  })
                : unregistered(home);
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
