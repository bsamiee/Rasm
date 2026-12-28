import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Number, Option, Order, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Servers = Schema.Array(Schema.Union([Schema.Struct(Struct.Record(['project', 'target'], Schema.String)), Schema.String, Schema.Null]));
const Reply = Schema.Struct({
    ...Struct.Record(['environment', 'routes', 'folders', 'reports', 'stdoutReporters', 'testProjects', 'packProjects'], Schema.Array(Schema.String)),
    workers: Schema.Int,
    servers: Servers,
    suites: Schema.Array(Schema.Struct({ ...Struct.Record(['outputDir', 'testDir'], Schema.String), ...Struct.Record(['test', 'pack'], Schema.Boolean), workers: Schema.Int, servers: Servers, ...Struct.Record(['files', 'patterns'], Schema.Array(Schema.String)) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isUnder = (path: string, folder: string): boolean => NxWorkspace.isContained(posix.relative(folder, path));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: Plugin.configFile('playwright'),
    technology: 'playwright',
    cleanSharedCache: (cwd, exec) => ({ cwd, cacheCommands: [['playwright', 'clear-cache']], metadata: { description: 'Under configuration cache, empties the Playwright transform cache every config shares', help: Plugin.help(`${exec} playwright clear-cache --help`, '--config', '<file>') } }),
    options: Schema.Struct({ outputPath: Schema.optionalKey(Schema.NonEmptyString) }),
    nodes: (_missed, context) => {
        const { options, workspaceRoot, commands, nxExecutor, targetName, isProject, readProjectSettings, resolveOutput, browserInputs } = context;
        return (file: string) => {
            const home = posix.dirname(file);
            return isProject(home)
                ? Effect.gen(function* () {
                      const { platforms, ...sections } = readProjectSettings(home);
                      const resolvedOutput = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, home));
                      const config = yield* Plugin.config({
                          context,
                          file,
                          module: import.meta.resolve('#/resolve-config'),
                          reply: Reply,
                          task: { variables: resolvedOutput === undefined ? {} : { PLAYWRIGHT_OUTPUT_DIR: join(workspaceRoot, resolvedOutput) } },
                          specifiers: ['@playwright/test'],
                          codegen: targetName('codegen'),
                      });
                      const resolved = config.evaluated;
                      const { suites } = resolved;
                      const output = UndefinedOr.map(resolvedOutput, (folder) => {
                          const relativeFolder = posix.relative(home, folder);
                          const env = { PLAYWRIGHT_OUTPUT_DIR: relativeFolder };
                          return { env, testFlags: [`--output=${posix.join(relativeFolder, 'test-results')}`], testEnv: { ...env, ...Record.fromIterableWith(resolved.routes, (name) => [`PLAYWRIGHT_${name.toUpperCase()}_OUTPUT_DIR`, posix.join(relativeFolder, name)]) } };
                      });
                      const testSuites = suites.filter(Struct.get('test'));
                      const packSuites = suites.filter(Struct.get('pack'));
                      const vitestFolders = Array.match(testSuites, { onEmpty: Array.empty<string>, onNonEmpty: () => (NxWorkspace.dependencyNames(sections).includes('vitest') ? NxWorkspace.ancestorsOrSelf(home) : [home]) });
                      const vitest = Array.findFirst(vitestFolders, (dir) => Plugin.hasConfig(join(workspaceRoot, dir), 'vitest'));
                      const rows = [
                          {
                              verb: 'test',
                              merge: Option.isSome(vitest),
                              reachable: testSuites,
                              projects: resolved.testProjects,
                              flags: output?.testFlags ?? [],
                              variables: output?.testEnv,
                              outputs: [...(output === undefined ? testSuites.map(Struct.get('outputDir')) : resolved.folders), ...resolved.reports],
                              description: `Runs every Playwright project a run without --project selects and ${targetName('pack')} does not run, with the projects each depends on and its teardown, after builds of dependencies and once each reused webServer task is ready`,
                          },
                          {
                              verb: 'pack',
                              merge: false,
                              reachable: packSuites,
                              projects: resolved.packProjects,
                              flags: resolved.stdoutReporters.length > 0 ? [`--reporter=${resolved.stdoutReporters.join(',')}`] : [],
                              variables: output?.env,
                              outputs: packSuites.map(Struct.get('outputDir')),
                              description: `Writes files of Playwright projects ${resolved.packProjects.join(', ')} into their outputDir, which playwright test empties first, with the projects each depends on and its teardown, reporting through the config reporters that write no files, else the Playwright default reporter`,
                          },
                      ]
                          .values()
                          .filter(({ reachable }) => reachable.length > 0)
                          .map(({ reachable, projects, ...row }) => {
                              const maxWorkers = Number.min(resolved.workers, context.parallel);
                              return {
                                  ...row,
                                  servers: [...resolved.servers, ...reachable.flatMap(Struct.get('servers'))],
                                  run: (...extraFlags: readonly string[]) => ['playwright', 'test', '--forbid-only', '--workers={args.workers}', ...projects.map((name) => `--project=${name}`), ...row.flags, ...extraFlags],
                                  outsideTestDirs: reachable.flatMap(({ testDir }) => (NxWorkspace.isContained(testDir) && !isUnder(testDir, home) ? NxWorkspace.filesIn(testDir) : [])),
                                  files: new Set(reachable.flatMap(Struct.get('files'))),
                                  weight: Number.clamp(Number.sumAll(reachable.map(Struct.get('workers'))), { minimum: 1, maximum: maxWorkers }),
                              };
                          })
                          .toArray();
                      const targets = rows.map(({ verb, merge, run, variables, outputs, description, files, weight, servers, outsideTestDirs }) => {
                          const tasks = servers.flatMap((server) => (Predicate.isObject(server) ? [server] : []));
                          const dependsOn = [...config.dependsOn, `^${targetName('build')}`, ...Record.collect(Array.groupBy(tasks, Struct.get('target')), (target, group) => ({ projects: Array.dedupe(group.map(Struct.get('project'))).toSorted(Order.String), target, waitFor: 'ready' as const }))];
                          const envInputs = [...Array.difference(resolved.environment, ['CI', 'GITHUB_ACTIONS']), ...(servers.length > 0 ? ['HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'no_proxy', 'all_proxy', 'NODE_EXTRA_CA_CERTS'] : [])].map((name) => ({ env: name }));
                          return {
                              verb,
                              platforms,
                              channels: [],
                              merge,
                              target: {
                                  executor: nxExecutor('run'),
                                  weight,
                                  options: { commands: [run()], cwd: home, ...(variables !== undefined && { env: variables }) },
                                  configurations: { headed: { commands: [run('--headed')], channels: ['display'] } },
                                  dependsOn,
                                  cache: true,
                                  ...(servers.length > 0 && tasks.length === 0 && { parallelism: false }),
                                  inputs: ['default', ...browserInputs, ...outsideTestDirs, ...config.inputs, ...envInputs, ...rows.flatMap((other) => (other.verb === verb ? [] : [...other.files.difference(files)])).map((testFile) => NxWorkspace.exclusion(home, escapeGlob(testFile)))],
                                  outputs: Array.dedupe(outputs.flatMap((path) => (NxWorkspace.isContained(path) ? [NxWorkspace.fileset(path)] : []))),
                                  metadata: { description, help: Plugin.help(`${commands().exec} playwright test --help`, '--project', '<name>') },
                              },
                          };
                      });
                      const suiteGlobs = suites.flatMap(({ testDir, patterns }) => (NxWorkspace.isContained(testDir) ? patterns.map((pattern) => posix.join(escapeGlob(testDir), pattern)) : []));
                      return {
                          projects: { [home]: { targets } },
                          ...Struct.pick(config, ['externalNodes', 'sources', 'installed']),
                          listings: [...suiteGlobs, ...Option.match(vitest, { onNone: () => vitestFolders, onSome: Array.of<string> }).map((dir) => Plugin.configFile('vitest', escapeGlob(dir)))],
                          environment: resolved.environment,
                          warnings: rows.flatMap(({ verb, servers }) => servers.filter(Predicate.isString).map((line) => `${file}: webServer command "${line}" names no Nx task, so ${targetName(verb)} waits for none`)),
                      };
                  })
                : {};
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
