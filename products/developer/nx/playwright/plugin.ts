import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { evaluate } from '@rasm/nx/evaluate';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLAYWRIGHT_CONFIG_GLOB = '**/playwright.config.{js,mjs,ts,cjs,mts,cts}';
const NX_RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/u;
const NX_COMMAND = /(?:^|\s)nx(?:@\S+)?\s/u;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ outputPath: Schema.optionalKey(Schema.NonEmptyString) })) {}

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

const isUnder = (at: string, folder: string): boolean => NxWorkspace.isContained(posix.relative(folder, at));

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: PLAYWRIGHT_CONFIG_GLOB,
    technology: 'playwright',
    options: Options,
    nodes: (_missed, { options, workspaceRoot, configFiles, exec, execWords, nxExecutor, targetName, isProject, input, relativize, readJson, resolveOutput, unregistered, platformInput, readDeclaredTargets }) => {
        const [registered, unregisteredConfigs] = Array.partition(configFiles, (at) => (isProject(posix.dirname(at)) ? Result.succeed(at) : Result.fail(at)));
        const firstProjectConfig = Array.isReadonlyArrayNonEmpty(registered) ? Array.min(registered, Order.String) : undefined;
        return (file: string) => {
            const home = posix.dirname(file);
            return isProject(home)
                ? Effect.gen(function* () {
                      const declaredPackages = Option.match(readJson(posix.join(home, 'package.json'), NxWorkspace.Dependencies), { onNone: Array.empty<string>, onSome: (held) => NxWorkspace.Dependencies.names(held, ['dependencies', 'devDependencies']) });
                      const resolvedOutput = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, home));
                      const resolved = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: Reply, source: { workspaceRoot, file }, task: { ...(resolvedOutput !== undefined && { outputPath: resolvedOutput }) }, fresh: true });
                      const scripts = resolved.scripts.map(relativize).filter(NxWorkspace.isContained);
                      const loadedWithScripts = Array.dedupe([...resolved.loaded, ...scripts]);
                      const { packages, installed } = NxWorkspace.findPackages({ workspaceRoot, file, specifiers: ['@playwright/test', ...declaredPackages], loaded: loadedWithScripts });
                      const [tasks, unparsed] = Array.partition(resolved.commands, (command) => Result.mapError(Schema.decodeUnknownResult(Target)(NX_RUN.exec(command)?.groups), () => command));
                      const suites = resolved.suites.map((suite) => ({
                          ...suite,
                          testDir: relativize(suite.testDir),
                          outputDir: relativize(suite.outputDir),
                          files: suite.files.map(relativize).filter(NxWorkspace.isContained),
                      }));
                      const testDirs = Array.dedupe(suites.map(Struct.get('testDir')).filter(NxWorkspace.isContained));
                      const scanned = testDirs.map((dir) => posix.join(escapeGlob(dir), '**/*'));
                      const outsideTestDirs = testDirs.filter((dir) => !isUnder(dir, home)).map((dir) => NxWorkspace.fileset(dir, '**/*'));
                      const reported = Array.dedupe(resolved.reported.map(relativize).filter(NxWorkspace.isContained));
                      const to = posix.relative(home, resolvedOutput ?? home);
                      const outputFolders = Array.fromNullishOr(resolvedOutput).flatMap((at) => ['test-results', ...resolved.routes].map((leaf) => posix.join(at, leaf)));
                      const apart = (at: string): boolean => !outputFolders.some((folder) => isUnder(at, folder));
                      const packed = suites.filter(({ files, outputDir }) => files.length > 0 && resolvedOutput !== undefined && isUnder(outputDir, resolvedOutput) && apart(outputDir));
                      const reach = (chosen: typeof suites) => {
                          const names = new Set(chosen.flatMap(Struct.get('closure')));
                          return suites.filter(({ name }) => names.has(name));
                      };
                      const reached = new Set(reach(packed).map(Struct.get('name')));
                      const tested = packed.length > 0 ? suites.filter(({ name, default: selectable, files }) => selectable && files.length > 0 && !reached.has(name)) : suites;
                      const configInput = NxWorkspace.configInputs({
                          workspaceRoot,
                          root: home,
                          input: input(home),
                          loaded: loadedWithScripts,
                          packages,
                          codegen: targetName('codegen'),
                          declared: readDeclaredTargets(home),
                      });
                      const dependsOn = [
                          ...configInput.dependsOn,
                          `^${targetName('build')}`,
                          ...Record.collect(Array.groupBy(tasks, Struct.get('target')), (target, servers) => ({ projects: Array.dedupe(servers.map(Struct.get('project'))).toSorted(Order.String), target, waitFor: 'ready' as const })),
                      ];
                      const envInputs = Array.dedupe([...resolved.environment.filter((name) => name !== 'CI'), ...(resolved.hasWebServer ? ['HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'no_proxy', 'all_proxy', 'NODE_EXTRA_CA_CERTS'] : [])]).map((name) => ({ env: name }));
                      const rows = [
                          {
                              verb: 'test',
                              merge: true,
                              chosen: tested,
                              flags: resolvedOutput === undefined ? [] : [`--output=${posix.join(to, 'test-results')}`],
                              options: Array.match(resolved.routes, { onEmpty: () => ({}), onNonEmpty: (routes) => ({ env: Record.fromIterableWith(routes, (name) => [`PLAYWRIGHT_${name.toUpperCase()}_OUTPUT_DIR`, posix.join(to, name)]) }) }),
                              inputs: [],
                              outputs: [...outputFolders, ...(resolvedOutput === undefined ? tested.map(Struct.get('outputDir')) : []), ...reported.filter(apart)],
                              description: `Runs every Playwright project a run without --project selects and ${targetName('pack')} does not run, with the projects each depends on and its teardown, after builds of dependencies and once each reused webServer task is ready`,
                          },
                          {
                              verb: 'pack',
                              merge: false,
                              chosen: packed,
                              flags: ['--reporter=list'],
                              options: {},
                              inputs: [platformInput],
                              outputs: reach(packed).map(Struct.get('outputDir')),
                              description: `Writes files of Playwright projects ${packed.map(({ name }) => name).join(', ')} into their outputDir, which playwright test empties first, with the projects each depends on and its teardown`,
                          },
                      ]
                          .filter(({ chosen }) => chosen.length > 0)
                          .map((row) => ({ ...row, files: new Set(reach(row.chosen).flatMap(Struct.get('files'))) }));
                      const targets = rows.map(({ verb, merge, chosen, flags, options, inputs, outputs, description, files }) => ({
                          verb,
                          merge,
                          target: {
                              executor: nxExecutor('run'),
                              options: { commands: [[...execWords(), 'playwright', 'test', '--forbid-only', ...(packed.length > 0 ? chosen.map(({ name }) => `--project=${name}`) : []), ...flags]], cwd: home, ...options },
                              dependsOn,
                              cache: true,
                              inputs: [
                                  'default',
                                  ...outsideTestDirs,
                                  ...configInput.inputs,
                                  ...envInputs,
                                  ...inputs,
                                  ...rows.flatMap((other) => (other.verb === verb ? [] : [...other.files.difference(files)])).map((at) => `!${NxWorkspace.fileset(at)}`),
                              ],
                              outputs: Array.dedupe(outputs.filter(NxWorkspace.isContained)).map((at) => NxWorkspace.fileset(at)),
                              metadata: { description, help: Plugin.help(`${exec()} playwright test --help`, '--project', '<name>') },
                          },
                      }));
                      return {
                          projects: {
                              [home]: {
                                  targets,
                                  ...(file === firstProjectConfig && {
                                      clean: {
                                          cacheCommands: [{ command: Array.make('playwright', 'clear-cache'), cwd: home }],
                                          metadata: {
                                              description: 'Under configuration cache, empties the Playwright transform cache every config shares',
                                              help: Plugin.help(`${exec()} playwright clear-cache --help`, '--config', '<file>'),
                                          },
                                      },
                                  }),
                              },
                          },
                          sources: Array.dedupe([...resolved.loaded, ...configInput.tsconfigs, posix.join(home, 'package.json'), ...(unregisteredConfigs.some((at) => Order.String(at, file) < 0) ? NxWorkspace.MANIFESTS : [])]).map(escapeGlob),
                          listings: Array.dedupe([...scanned, PLAYWRIGHT_CONFIG_GLOB, ...configFiles.filter((at) => Order.String(at, file) < 0).flatMap((at) => ['project.json', 'package.json'].map((name) => escapeGlob(posix.join(posix.dirname(at), name))))]),
                          installed,
                          environment: resolved.environment,
                          warnings: unparsed.filter((line) => NX_COMMAND.test(line)).map((line) => `${file}: webServer command "${line}" names no Nx task, so ${targetName('test')} waits for none`),
                      };
                  })
                : unregistered(home);
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
