import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Number, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NX_RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/v;
const NX_COMMAND = /(?:^|\s)nx(?:@\S+)?\s/v;

// --- [TYPES] ---------------------------------------------------------------------------

const decodeTarget = Schema.decodeUnknownResult(Schema.Struct(Struct.Record(['project', 'target'], Schema.String)));
const Reply = Schema.Struct({
    ...Struct.Record(['environment', 'routes', 'reports', 'stdoutReporters', 'commands'], Schema.Array(Schema.String)),
    workers: Schema.Int,
    hasWebServer: Schema.Boolean,
    suites: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'outputDir', 'testDir'], Schema.String), default: Schema.Boolean, workers: Schema.Int, ...Struct.Record(['closure', 'files', 'patterns'], Schema.Array(Schema.String)) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isUnder = (path: string, folder: string): boolean => NxWorkspace.isContained(posix.relative(folder, path));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: Plugin.configFile('playwright'),
    technology: 'playwright',
    options: Schema.Struct({ outputPath: Schema.optionalKey(Schema.NonEmptyString) }),
    nodes: (_missed, context) => {
        const { options, workspaceRoot, configFiles, commands, nxExecutor, targetName, isProject, relativize, readProjectSettings, resolveOutput, browserInputs } = context;
        const primaryCacheOwner = configFiles.toSorted().find((file) => isProject(posix.dirname(file)));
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
                      const [tasks, unparsed] = Array.partition(resolved.commands, (command) => Result.mapError(decodeTarget(NX_RUN.exec(command)?.groups), () => command));
                      const suites = resolved.suites.map((suite) => ({ ...suite, testDir: relativize(suite.testDir), outputDir: relativize(suite.outputDir), files: suite.files.flatMap((testFile) => Option.toArray(Option.liftPredicate(relativize(testFile), NxWorkspace.isContained))) }));
                      const outsideTestDirs = suites.flatMap(({ testDir }) => (NxWorkspace.isContained(testDir) && !isUnder(testDir, home) ? NxWorkspace.filesIn(testDir) : []));
                      const reports = resolved.reports.map(relativize);
                      const output = UndefinedOr.map(resolvedOutput, (folder) => {
                          const relativeFolder = posix.relative(home, folder);
                          const env = { PLAYWRIGHT_OUTPUT_DIR: relativeFolder };
                          return {
                              folder,
                              folders: ['test-results', ...resolved.routes].map((leaf) => posix.join(folder, leaf)),
                              env,
                              testFlags: [`--output=${posix.join(relativeFolder, 'test-results')}`],
                              testEnv: { ...env, ...Record.fromIterableWith(resolved.routes, (name) => [`PLAYWRIGHT_${name.toUpperCase()}_OUTPUT_DIR`, posix.join(relativeFolder, name)]) },
                          };
                      });
                      const isOutsideOutput = (path: string): boolean => output?.folders.some((folder) => isUnder(path, folder)) !== true;
                      const packSuites = suites.filter(({ outputDir, files }) => files.length > 0 && output !== undefined && isUnder(outputDir, output.folder) && isOutsideOutput(outputDir));
                      const reach = (roots: typeof suites) => {
                          const names = new Set(roots.flatMap(Struct.get('closure')));
                          return suites.filter(({ name }) => names.has(name));
                      };
                      const packClosure = new Set(reach(packSuites).map(Struct.get('name')));
                      const testSuites = packSuites.length > 0 ? suites.filter((suite) => suite.default && suite.files.length > 0 && !packClosure.has(suite.name)) : suites;
                      const hasVitest = [home, ...(NxWorkspace.dependencyNames(sections).includes('vitest') ? NxWorkspace.ancestors(home) : [])].some((dir) => Plugin.hasConfig(join(workspaceRoot, dir), 'vitest'));
                      const dependsOn = [...config.dependsOn, `^${targetName('build')}`, ...Record.collect(Array.groupBy(tasks, Struct.get('target')), (target, servers) => ({ projects: Array.dedupe(servers.map(Struct.get('project'))).toSorted(Order.String), target, waitFor: 'ready' as const }))];
                      const envInputs = [...Array.difference(resolved.environment, ['CI', 'GITHUB_ACTIONS']), ...(resolved.hasWebServer ? ['HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'no_proxy', 'all_proxy', 'NODE_EXTRA_CA_CERTS'] : [])].map((name) => ({ env: name }));
                      const rows = [
                          {
                              verb: 'test',
                              merge: hasVitest,
                              rowSuites: testSuites,
                              flags: output?.testFlags ?? [],
                              variables: output?.testEnv,
                              outputs: [...(output?.folders ?? testSuites.map(Struct.get('outputDir'))), ...reports.filter(isOutsideOutput)],
                              description: `Runs every Playwright project a run without --project selects and ${targetName('pack')} does not run, with the projects each depends on and its teardown, after builds of dependencies and once each reused webServer task is ready`,
                          },
                          {
                              verb: 'pack',
                              merge: false,
                              rowSuites: packSuites,
                              flags: resolved.routes.length > 0 || resolved.reports.length > 0 ? [`--reporter=${resolved.stdoutReporters.join(',')}`] : [],
                              variables: output?.env,
                              outputs: reach(packSuites).map(Struct.get('outputDir')),
                              description: `Writes files of Playwright projects ${packSuites.map(({ name }) => name).join(', ')} into their outputDir, which playwright test empties first, with the projects each depends on and its teardown, reporting through the config reporters that write no files, else the Playwright default reporter`,
                          },
                      ]
                          .values()
                          .filter(({ rowSuites }) => rowSuites.length > 0)
                          .map((row) => {
                              const reachable = reach(row.rowSuites);
                              const maxWorkers = Number.min(resolved.workers, context.parallel);
                              return {
                                  ...row,
                                  run: (...extraFlags: readonly string[]) => ['playwright', 'test', '--forbid-only', '--workers={args.workers}', ...(packSuites.length > 0 ? row.rowSuites.map(({ name }) => `--project=${name}`) : []), ...row.flags, ...extraFlags],
                                  files: new Set(reachable.flatMap(Struct.get('files'))),
                                  weight: Number.clamp(Number.sumAll(reachable.map(Struct.get('workers'))), { minimum: 1, maximum: maxWorkers }),
                              };
                          })
                          .toArray();
                      const targets = rows.map(({ verb, merge, run, variables, outputs, description, files, weight }) => ({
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
                              ...(resolved.hasWebServer && tasks.length === 0 && { parallelism: false }),
                              inputs: ['default', ...browserInputs, ...outsideTestDirs, ...config.inputs, ...envInputs, ...rows.flatMap((other) => (other.verb === verb ? [] : [...other.files.difference(files)])).map((testFile) => NxWorkspace.exclusion(home, escapeGlob(testFile)))],
                              outputs: Array.dedupe(outputs.flatMap((path) => (NxWorkspace.isContained(path) ? [NxWorkspace.fileset(path)] : []))),
                              metadata: { description, help: Plugin.help(`${commands().exec} playwright test --help`, '--project', '<name>') },
                          },
                      }));
                      const suiteGlobs = suites.flatMap(({ testDir, patterns }) => (NxWorkspace.isContained(testDir) ? patterns.map((pattern) => posix.join(escapeGlob(testDir), pattern)) : []));
                      return {
                          projects: {
                              [home]: {
                                  targets,
                                  ...(file === primaryCacheOwner && {
                                      clean: {
                                          cacheCommands: [{ command: Array.make('playwright', 'clear-cache'), cwd: home }],
                                          metadata: { description: 'Under configuration cache, empties the Playwright transform cache every config shares', help: Plugin.help(`${commands().exec} playwright clear-cache --help`, '--config', '<file>') },
                                      },
                                  }),
                              },
                          },
                          sources: config.sources,
                          folders: configFiles.map(posix.dirname),
                          listings: [...suiteGlobs, Plugin.configFile('playwright'), Plugin.configFile('vitest')],
                          installed: config.installed,
                          environment: resolved.environment,
                          warnings: unparsed.flatMap((line) => (NX_COMMAND.test(line) ? [`${file}: webServer command "${line}" names no Nx task, so ${targetName('test')} waits for none`] : [])),
                      };
                  })
                : {};
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
