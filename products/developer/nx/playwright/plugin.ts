import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Effect, Number, Option, Order, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NX_RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/v;
const NX_COMMAND = /(?:^|\s)nx(?:@\S+)?\s/v;

// --- [TYPES] ---------------------------------------------------------------------------

const decodeTarget = Schema.decodeUnknownResult(Schema.Struct(Struct.Record(['project', 'target'], Schema.String)));
const Reply = Schema.Struct({
    ...Struct.Record(['environment', 'routes', 'reported', 'quiet', 'commands'], Schema.Array(Schema.String)),
    workers: Schema.Int,
    hasWebServer: Schema.Boolean,
    suites: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'outputDir', 'testDir'], Schema.String), default: Schema.Boolean, workers: Schema.Int, ...Struct.Record(['closure', 'files', 'patterns'], Schema.Array(Schema.String)) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isUnder = (at: string, folder: string): boolean => NxWorkspace.isContained(posix.relative(folder, at));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/playwright.config.{js,mjs,ts,cjs,mts,cts}',
    technology: 'playwright',
    options: Schema.Struct({ outputPath: Schema.optionalKey(Schema.NonEmptyString) }),
    nodes: (_missed, context) => {
        const { options, workspaceRoot, exec, nxExecutor, targetName, isProject, relativize, readJson, resolveOutput, generated, unregistered, platformInput } = context;
        return (file: string) => {
            const home = posix.dirname(file);
            return isProject(home)
                ? Effect.gen(function* () {
                      const declaredPackages = Option.match(readJson(posix.join(home, 'package.json'), WorkspaceDependencies), { onNone: Array.empty<string>, onSome: (held) => WorkspaceDependencies.names(held, ['dependencies', 'devDependencies', 'optionalDependencies']) });
                      const resolvedOutput = UndefinedOr.map(options.outputPath, (template) => resolveOutput(template, home));
                      const outputEnvironment = UndefinedOr.map(resolvedOutput, (at) => ({ PLAYWRIGHT_OUTPUT_DIR: at }));
                      const config = yield* Plugin.config({
                          context,
                          file,
                          worker: import.meta.resolve('#/worker'),
                          reply: Reply,
                          fresh: true,
                          task: { ...(outputEnvironment !== undefined && { outputPath: outputEnvironment.PLAYWRIGHT_OUTPUT_DIR, variables: Record.map(outputEnvironment, (at) => join(workspaceRoot, at)) }) },
                          specifiers: ['@playwright/test', ...declaredPackages],
                          codegen: targetName('codegen'),
                          extraSources: [posix.join(home, 'package.json')],
                      });
                      const resolved = config.evaluated;
                      const [tasks, unparsed] = Array.partition(resolved.commands, (command) => Result.mapError(decodeTarget(NX_RUN.exec(command)?.groups), () => command));
                      const suites = resolved.suites.map((suite) => ({ ...suite, testDir: relativize(suite.testDir), outputDir: relativize(suite.outputDir), files: suite.files.flatMap((at) => Option.toArray(Option.liftPredicate(relativize(at), NxWorkspace.isContained))) }));
                      const outsideTestDirs = Array.dedupe(suites.flatMap(({ testDir }) => (NxWorkspace.isContained(testDir) && !isUnder(testDir, home) ? [testDir] : []))).flatMap((dir) => [NxWorkspace.fileset(dir, '**/*'), `!${NxWorkspace.fileset(dir, '**/*.md')}`]);
                      const reported = Array.dedupe(resolved.reported.flatMap((at) => Option.toArray(Option.liftPredicate(relativize(at), NxWorkspace.isContained))));
                      const located = UndefinedOr.map(
                          outputEnvironment,
                          Record.map((at) => posix.relative(home, at)),
                      );
                      const to = located?.PLAYWRIGHT_OUTPUT_DIR ?? '';
                      const outputFolders = Array.fromNullishOr(resolvedOutput).flatMap((at) => ['test-results', ...resolved.routes].map((leaf) => posix.join(at, leaf)));
                      const apart = (at: string): boolean => !outputFolders.some((folder) => isUnder(at, folder));
                      const packable = suites.filter(({ outputDir }) => resolvedOutput !== undefined && isUnder(outputDir, resolvedOutput) && apart(outputDir));
                      const packed = packable.filter(({ files }) => files.length > 0);
                      const reach = (chosen: typeof suites) => {
                          const names = new Set(chosen.flatMap(Struct.get('closure')));
                          return suites.filter(({ name }) => names.has(name));
                      };
                      const reached = new Set(reach(packed).map(Struct.get('name')));
                      const tested = packed.length > 0 ? suites.filter(({ name, default: selectable, files }) => selectable && files.length > 0 && !reached.has(name)) : suites;
                      const vitestAncestors = [home, ...(declaredPackages.includes('vitest') ? NxWorkspace.ancestors(home) : [])];
                      const hasVitest = vitestAncestors.some((dir) => Plugin.hasConfig(join(workspaceRoot, dir), 'vitest'));
                      const reads = generated(Array.dedupe(suites.flatMap(Struct.get('files'))));
                      const dependsOn = [...config.dependsOn, ...reads.dependsOn, `^${targetName('build')}`, ...Record.collect(Array.groupBy(tasks, Struct.get('target')), (target, servers) => ({ projects: Array.dedupe(servers.map(Struct.get('project'))).toSorted(Order.String), target, waitFor: 'ready' as const }))];
                      const envInputs = Array.dedupe([...resolved.environment.filter((name) => name !== 'CI' && name !== 'GITHUB_ACTIONS'), ...(resolved.hasWebServer ? ['HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'no_proxy', 'all_proxy', 'NODE_EXTRA_CA_CERTS'] : [])]).map(
                          (name) => ({ env: name }),
                      );
                      const rows = [
                          {
                              verb: 'test',
                              merge: hasVitest,
                              chosen: tested,
                              flags: resolvedOutput === undefined ? [] : [`--output=${posix.join(to, 'test-results')}`],
                              variables: UndefinedOr.map(located, (held) => ({ ...held, ...Record.fromIterableWith(resolved.routes, (name) => [`PLAYWRIGHT_${name.toUpperCase()}_OUTPUT_DIR`, posix.join(to, name)]) })),
                              outputs: [...outputFolders, ...(resolvedOutput === undefined ? tested.map(Struct.get('outputDir')) : []), ...reported.filter(apart)],
                              description: `Runs every Playwright project a run without --project selects and ${targetName('pack')} does not run, with the projects each depends on and its teardown, after builds of dependencies and once each reused webServer task is ready`,
                          },
                          {
                              verb: 'pack',
                              merge: false,
                              chosen: packed,
                              flags: resolved.routes.length > 0 || resolved.reported.length > 0 ? [`--reporter=${resolved.quiet.join(',')}`] : [],
                              variables: located,
                              outputs: reach(packed).map(Struct.get('outputDir')),
                              description: `Writes files of Playwright projects ${packed.map(({ name }) => name).join(', ')} into their outputDir, which playwright test empties first, with the projects each depends on and its teardown, reporting through the config reporters that write no files, else the Playwright default reporter`,
                          },
                      ]
                          .values()
                          .filter(({ chosen }) => chosen.length > 0)
                          .map((row) => {
                              const reachable = reach(row.chosen);
                              return { ...row, files: new Set(reachable.flatMap(Struct.get('files'))), weight: Number.clamp(Number.sumAll(reachable.map(Struct.get('workers'))), { minimum: 1, maximum: resolved.workers }) };
                          })
                          .toArray();
                      const targets = rows.map(({ verb, merge, chosen, flags, variables, outputs, description, files, weight }) => ({
                          verb,
                          channels: [],
                          merge,
                          target: {
                              executor: nxExecutor('run'),
                              weight,
                              options: { commands: [['playwright', 'test', '--forbid-only', ...(packed.length > 0 ? chosen.map(({ name }) => `--project=${name}`) : []), ...flags]], cwd: home, ...(variables !== undefined && { env: variables }) },
                              dependsOn,
                              cache: true,
                              ...(resolved.hasWebServer && tasks.length === 0 && { parallelism: false }),
                              inputs: [
                                  'default',
                                  'browser' in (context.nxJsonConfiguration.namedInputs ?? {}) ? 'browser' : platformInput,
                                  ...outsideTestDirs,
                                  ...config.inputs,
                                  ...envInputs,
                                  ...rows
                                      .flatMap((other) => (other.verb === verb ? [] : [...other.files.difference(files)]))
                                      .map((at) => {
                                          const rel = posix.relative(home, at);
                                          return `!${NxWorkspace.isContained(rel) ? posix.join('{projectRoot}', escapeGlob(rel)) : NxWorkspace.fileset(at)}`;
                                      }),
                              ],
                              outputs: Array.dedupe(outputs.flatMap((at) => (NxWorkspace.isContained(at) ? [NxWorkspace.fileset(at)] : []))),
                              metadata: { description, help: Plugin.help(`${exec()} playwright test --help`, '--project', '<name>') },
                          },
                      }));
                      const scanned = suites.flatMap(({ testDir, patterns }) => (NxWorkspace.isContained(testDir) ? patterns.map((pattern) => posix.join(escapeGlob(testDir), pattern)) : []));
                      return {
                          projects: {
                              [home]: {
                                  targets,
                                  clean: {
                                      cacheCommands: [{ command: Array.make('playwright', 'clear-cache'), cwd: home }],
                                      metadata: { description: 'Under configuration cache, empties the Playwright transform cache every config shares', help: Plugin.help(`${exec()} playwright clear-cache --help`, '--config', '<file>') },
                                  },
                              },
                          },
                          sources: Array.dedupe([...config.sources, ...reads.sources]),
                          listings: Array.dedupe([...scanned, ...vitestAncestors.map((dir) => posix.join(escapeGlob(dir), 'vitest.config.{js,mjs,ts,cjs,mts,cts}'))]),
                          installed: config.installed,
                          environment: resolved.environment,
                          warnings: unparsed.flatMap((line) => (NX_COMMAND.test(line) ? [`${file}: webServer command "${line}" names no Nx task, so ${targetName('test')} waits for none`] : [])),
                      };
                  })
                : unregistered(home);
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
