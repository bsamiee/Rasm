import { posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Effect, Option, Order, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Context = Omit<Parameters<Parameters<typeof createPlugin>[0]['nodes']>[2], 'options'>;

interface Prepared {
    readonly firstProjectConfig: string | undefined;
    readonly unregisteredConfigs: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLAYWRIGHT_CONFIG_GLOB = '**/playwright.config.{js,mjs,ts,cjs,mts,cts}';
const WORKSPACE_MANIFESTS = ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const;
const NX_RUN = /^(?:(?:npx|yarn|bunx?|bun x|pnpm(?: exec)?|pnpx) )?nx (?:run (?<project>[^\s:]+):(?<target>[^\s:]+)|(?<target>\S+) (?<project>[^\s:]+))$/u;
const NX_COMMAND = /(?:^|\s)nx(?:@\S+)?\s/u;
const PLATFORM_RUNTIME = { runtime: 'node -p process.platform+process.arch' } as const;
const WEB_SERVER_ENV = ['HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'no_proxy', 'all_proxy', 'NODE_EXTRA_CA_CERTS'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.String),
        testTargetName: Schema.optionalKey(Schema.NonEmptyString),
        packTargetName: Schema.optionalKey(Schema.NonEmptyString),
        buildTargetName: Schema.optionalKey(Schema.NonEmptyString),
        cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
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

const isUnder = (at: string, folder: string): boolean => evaluate.isContained(posix.relative(folder, at));

const normalizeOutputTemplate = (raw: string | undefined): string | undefined => {
    if (raw === undefined || !String.isNonEmpty(raw)) {
        return undefined;
    }
    const cleaned = normalizePath(raw).replace(/^(?:\{workspaceRoot\}\/+|\/+)/u, '');
    return String.isNonEmpty(cleaned) ? cleaned : undefined;
};

const partitionSuites = (suites: readonly Suite[], resolvedOutput: string | undefined, apart: (at: string) => boolean) => {
    const packed = suites.filter(({ files, outputDir }) => files.length > 0 && resolvedOutput !== undefined && isUnder(outputDir, resolvedOutput) && apart(outputDir));
    const reached = new Set(packed.flatMap(Struct.get('closure')));
    const tested = packed.length > 0 ? suites.filter(({ name, default: selectable, files }) => selectable && files.length > 0 && !reached.has(name)) : suites;
    const testedClosure = new Set(tested.flatMap(Struct.get('closure')));
    const packedFiles = new Set(suites.filter(({ name }) => reached.has(name)).flatMap(Struct.get('files')));
    const testedFiles = new Set(suites.filter(({ name }) => testedClosure.has(name)).flatMap(Struct.get('files')));
    const excludeFromTest = packed.length > 0 && tested.length > 0 ? [...packedFiles].filter((at) => !testedFiles.has(at)).map((at) => `!${posix.join('{workspaceRoot}', escapeGlob(at))}`) : [];
    const excludeFromPack = packed.length > 0 && tested.length > 0 ? [...testedFiles].filter((at) => !packedFiles.has(at)).map((at) => `!${posix.join('{workspaceRoot}', escapeGlob(at))}`) : [];
    return { packed, reached, tested, excludeFromTest, excludeFromPack };
};

const buildServerDependsOn = (servers: readonly Target[]) => Record.collect(Array.groupBy(servers, Struct.get('target')), (target, rows) => ({ projects: Array.dedupe(rows.map(Struct.get('project'))).toSorted(Order.String), target, waitFor: 'ready' as const }));

const evaluateConfig = Effect.fnUntraced(function* (file: string, options: Options, context: Context, prepared: Prepared) {
    const { workspaceRoot, configFiles, exec, targetName, isProject, isContained, input, relativize, readJson, resolveOutput, unregistered } = context;
    const home = posix.dirname(file);
    if (!isProject(home)) {
        return unregistered(home);
    }
    const manifest = posix.join(home, 'package.json');
    const declaredPackages = Option.match(readJson(manifest, PackageManifest), {
        onNone: Array.empty<string>,
        onSome: ({ dependencies, devDependencies }) => Record.keys({ ...dependencies, ...devDependencies }),
    });
    const outputTemplate = normalizeOutputTemplate(options.outputPath);
    const resolvedOutput = UndefinedOr.map(outputTemplate, (template) => resolveOutput(template, home));
    const resolved = yield* evaluate(WORKER_PATH, workspaceRoot, file, Reply, { ...(resolvedOutput !== undefined && { outputPath: resolvedOutput }) }, { fresh: true });
    const scripts = resolved.scripts.map(relativize).filter(isContained);
    const loadedWithScripts = Array.dedupe([...resolved.loaded, ...scripts]);
    const { packages, installed } = evaluate.findPackages(workspaceRoot, file, ['@playwright/test', ...declaredPackages], loadedWithScripts);
    const [tasks, unparsed] = Array.partition(resolved.commands, (command) => Result.mapError(Schema.decodeUnknownResult(Target)(NX_RUN.exec(command)?.groups), () => command));
    const testName = targetName('test');
    const packName = targetName('pack');
    const buildName = targetName('build');
    const warnings = unparsed.filter((command) => NX_COMMAND.test(command)).map((command) => `${file}: webServer command "${command}" names no Nx task, so ${testName} waits for none`);
    const suites = resolved.suites.map((suite) => ({
        ...suite,
        testDir: relativize(suite.testDir),
        outputDir: relativize(suite.outputDir),
        files: suite.files.map(relativize).filter(isContained),
    }));
    const testDirs = Array.dedupe(suites.map(Struct.get('testDir')).filter(isContained));
    const scanned = testDirs.map((dir) => posix.join(escapeGlob(dir), '**/*'));
    const outsideTestDirs = testDirs.filter((dir) => !isUnder(dir, home)).map((dir) => posix.join('{workspaceRoot}', escapeGlob(dir), '**/*'));
    const reported = Array.dedupe(resolved.reported.map(relativize).filter(isContained));
    const to = posix.relative(home, resolvedOutput ?? home);
    const resolvedFolders = resolvedOutput === undefined ? [] : ['test-results', ...resolved.routes].map((leaf) => posix.join(resolvedOutput, leaf));
    const outputFolders = outputTemplate === undefined ? [] : ['test-results', ...resolved.routes].map((leaf) => posix.join(outputTemplate, leaf));
    const apart = (at: string): boolean => !resolvedFolders.some((folder) => isUnder(at, folder));
    const { packed, reached, tested, excludeFromTest, excludeFromPack } = partitionSuites(suites, resolvedOutput, apart);
    const command = (chosen: readonly Suite[], ...flags: readonly string[]) => ['playwright', 'test', '--forbid-only', ...(packed.length > 0 ? chosen.map(({ name }) => `--project=${name}`) : []), ...flags];
    const configInput = yield* evaluate.configInputs({
        workspaceRoot,
        root: home,
        input: input(home),
        loaded: loadedWithScripts,
        packages,
    });
    const sharedDependsOn: NonNullable<TargetConfiguration['dependsOn']> = [...configInput.dependsOn, `^${buildName}`, ...buildServerDependsOn(tasks)];
    const envInputs = Array.dedupe([...resolved.environment.filter((name) => name !== 'CI'), ...(resolved.hasWebServer ? WEB_SERVER_ENV : [])]).map((name) => ({ env: name }));
    const sharedInputs: NonNullable<TargetConfiguration['inputs']> = ['default', ...outsideTestDirs, ...configInput.inputs, ...envInputs];
    const help = { command: `${exec} playwright test --help`, example: { args: ['--project', '<name>'] } };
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
                          inputs: [...sharedInputs, ...excludeFromTest],
                          outputs: Array.dedupe([...outputFolders, ...(resolvedOutput === undefined ? tested.map(Struct.get('outputDir')).filter(isContained).map(escapeGlob) : []), ...reported.filter(apart).map(escapeGlob)]).map((at) => posix.join('{workspaceRoot}', at)),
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
                          inputs: [...sharedInputs, PLATFORM_RUNTIME, ...excludeFromPack],
                          outputs: Array.dedupe(
                              suites
                                  .filter(({ name }) => reached.has(name))
                                  .map(Struct.get('outputDir'))
                                  .filter(isContained)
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
    const hasEarlierUnregistered = prepared.unregisteredConfigs.some((at) => Order.String(at, file) < 0);
    const isFirstConfig = file === prepared.firstProjectConfig;
    return {
        projects: {
            [home]: {
                ...(targets.length > 0 && { targets }),
                ...(isFirstConfig && {
                    clean: {
                        cacheCommands: [{ command: ['playwright', 'clear-cache'] as const, cwd: home }],
                        metadata: {
                            description: 'Under configuration cache, empties the Playwright transform cache every config shares',
                            help: { command: `${exec} playwright clear-cache --help`, example: { args: ['--config', '<file>'] } },
                        },
                    },
                }),
            },
        },
        sources: Array.dedupe([...resolved.loaded, ...configInput.tsconfigs, manifest, posix.join(home, 'project.json'), ...(hasEarlierUnregistered ? WORKSPACE_MANIFESTS : [])]).map(escapeGlob),
        listings: Array.dedupe([...scanned, PLAYWRIGHT_CONFIG_GLOB, ...earlierManifests]),
        installed,
        environment: resolved.environment,
        warnings,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const WORKER_SPECIFIER = import.meta.resolve('#/worker');
const WORKER_PATH = fileURLToPath(WORKER_SPECIFIER);

const plugin = createPlugin({
    module: import.meta.url,
    worker: WORKER_SPECIFIER,
    glob: PLAYWRIGHT_CONFIG_GLOB,
    technology: 'playwright',
    options: Options,
    prepare: (_missed, _options, { configFiles, isProject }): Prepared => {
        const [registered, unregisteredConfigs] = Array.partition(configFiles, (at) => (isProject(posix.dirname(at)) ? Result.succeed(at) : Result.fail(at)));
        return {
            firstProjectConfig: Array.isReadonlyArrayNonEmpty(registered) ? Array.min(registered, Order.String) : undefined,
            unregisteredConfigs,
        };
    },
    nodes: evaluateConfig,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
