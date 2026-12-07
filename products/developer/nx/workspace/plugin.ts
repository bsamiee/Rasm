import { basename, join, posix } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob, type PostTasksExecution, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Config, Console, Effect, FileSystem, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface RootState {
    readonly rootFile: string | undefined;
    readonly miseConfig: string | undefined;
    readonly miseLock: string | undefined;
    readonly miseDir: string | undefined;
    readonly environments: readonly string[];
    readonly hkConfig: string | undefined;
    readonly hasActions: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ANNOTATED = Config.withDefault(Config.Boolean('GITHUB_ACTIONS'), false);
const MISE_CANDIDATES = ['.config/mise.toml', 'mise.toml'] as const;
const HK_CANDIDATES = ['.config/hk.pkl', 'hk.pkl'] as const;
const ROOT_GLOBS = ['{.config/mise.toml,mise.toml}', '{.config/mise.*.lock,mise.*.lock}', '{.config/hk.pkl,hk.pkl}', '.github/workflows/*', '**/action.{yml,yaml}'] as const;
const ENV_ORDER: Order.Order<string> = Order.combine(
    Order.mapInput(Order.Number, (name: string) => name.split('-').length),
    Order.String,
);

// --- [MODELS] --------------------------------------------------------------------------

const JsonDocument = Schema.fromJsonString(Schema.Unknown);
const ProjectName = Schema.Struct({ name: Schema.NonEmptyString });
const PackageNxName = Schema.Struct({ nx: ProjectName });
const TargetMap = Schema.Record(Schema.String, Schema.Unknown);
const ProjectTargets = Schema.Struct({ targets: Schema.optionalKey(TargetMap) });
const PackageTargets = Schema.Struct({ nx: Schema.optionalKey(ProjectTargets) });

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        checkTargetName: Schema.optionalKey(Schema.NonEmptyString),
        checkMiseTargetName: Schema.optionalKey(Schema.NonEmptyString),
        fixTargetName: Schema.optionalKey(Schema.NonEmptyString),
        cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeMiseTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeJactionlintTargetName: Schema.optionalKey(Schema.NonEmptyString),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const pickPrimary = (found: readonly string[], candidates: readonly string[]) => candidates.find((candidate) => found.includes(candidate));

const miseInputs = (miseDir: string): NonNullable<TargetConfiguration['inputs']> => {
    const prefix = miseDir === '.' ? '' : `${miseDir}/`;
    return [`{workspaceRoot}/${prefix}mise*.toml`, `{workspaceRoot}/${prefix}miserc.toml`, `{workspaceRoot}/${prefix}mise*.lock`, ...(miseDir === '.config' ? ['{workspaceRoot}/.config/mise/locks/**/*'] : []), '{workspaceRoot}/rust-toolchain.toml', { runtime: 'mise --version' }];
};

const readOptionalJson = (file: string) =>
    FileSystem.FileSystem.use((fs) =>
        fs.readFileString(file).pipe(
            Effect.map(Schema.decodeOption(JsonDocument)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        ),
    );

const readRootProjectNames = Effect.fnUntraced(function* (workspaceRoot: string) {
    const [pkg, proj] = yield* Effect.all([readOptionalJson(join(workspaceRoot, 'package.json')), readOptionalJson(join(workspaceRoot, 'project.json'))], { concurrency: 'unbounded' });
    const resolved = Option.flatMap(proj, Schema.decodeUnknownOption(ProjectName)).pipe(
        Option.map(Struct.get('name')),
        Option.orElse(() => Option.flatMap(pkg, Schema.decodeUnknownOption(PackageNxName)).pipe(Option.map(({ nx }) => nx.name))),
        Option.orElse(() => Option.flatMap(pkg, Schema.decodeUnknownOption(ProjectName)).pipe(Option.map(Struct.get('name')))),
    );
    return new Set(Option.match(resolved, { onNone: () => [basename(workspaceRoot), '.'], onSome: (name) => [name] }));
});

const isBridgedTarget = (value: unknown): value is TargetConfiguration => Predicate.isObject(value) && (value['executor'] !== undefined || value['command'] !== undefined || value['inputs'] !== undefined);

const filterBridged = (targets: Readonly<Record<string, unknown>> | undefined): Readonly<Record<string, TargetConfiguration>> => Record.filter(targets ?? {}, (target, name): target is TargetConfiguration => name.includes('--') && isBridgedTarget(target));

const scanRoot = Effect.fnUntraced(function* (missed: readonly string[], configFiles: readonly string[], multiGlob: (globs: readonly string[]) => Promise<readonly (readonly string[])[]>) {
    const rootFile = pickPrimary(configFiles, ['package.json', 'project.json']);
    if (rootFile === undefined || !missed.includes(rootFile)) {
        return { rootFile, miseConfig: undefined, miseLock: undefined, miseDir: undefined, environments: [], hkConfig: undefined, hasActions: false } satisfies RootState;
    }
    const [miseFiles = [], lockFiles = [], hkFiles = [], workflows = [], actions = []] = yield* Effect.tryPromise({
        try: () => multiGlob(ROOT_GLOBS),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to scan workspace root maintenance files'),
    });
    const miseConfig = pickPrimary(miseFiles, MISE_CANDIDATES);
    const miseDir = miseConfig === undefined ? undefined : posix.dirname(miseConfig);
    const miseLock = miseDir === undefined ? undefined : posix.join(miseDir, 'mise.lock');
    const environments =
        miseDir === undefined
            ? []
            : Array.sort(
                  lockFiles
                      .filter((file) => posix.dirname(file) === miseDir)
                      .map((file) => posix.basename(file, '.lock').slice('mise.'.length))
                      .filter(String.isNonEmpty),
                  ENV_ORDER,
              );
    return {
        rootFile,
        miseConfig,
        miseLock,
        miseDir,
        environments,
        hkConfig: pickPrimary(hkFiles, HK_CANDIDATES),
        hasActions: workflows.length > 0 || actions.length > 0,
    } satisfies RootState;
});

const afterRun = Effect.fnUntraced(function* (options: Options, { taskResults, workspaceRoot }: Parameters<PostTasksExecution>[1]) {
    const results = Record.values(taskResults);
    const unsuccessful = (yield* ANNOTATED) ? results.filter(({ status }) => status === 'failure' || status === 'stopped') : [];
    yield* Effect.forEach(unsuccessful, ({ task: { id }, status, code }) => Console.log(`::error title=${id.replaceAll(/[%\r\n:,]/gu, encodeURIComponent)}::${`${id} ended in ${status} with exit code ${code}`.replaceAll(/[%\r\n]/gu, encodeURIComponent)}`), { discard: true });
    const cleanName = options.cleanTargetName ?? 'clean';
    const cleaned = results.filter(({ status, task: { target } }) => status === 'success' && target.target === cleanName && target.configuration === 'cache');
    if (cleaned.length === 0) {
        return;
    }
    const roots = yield* readRootProjectNames(workspaceRoot);
    if (!cleaned.some(({ task: { target } }) => roots.has(target.project))) {
        return;
    }
    const { run } = yield* Effect.tryPromise({
        try: () => import('@rasm/process/run'),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to load @rasm/process/run'),
    });
    yield* run([execPath, fileURLToPath(import.meta.resolve('nx/bin/nx')), 'reset'], { cwd: workspaceRoot, stdout: 'inherit', stderr: 'inherit' });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '**/{package,project}.json',
    options: Options,
    prepare: (missed, _options, { configFiles, multiGlob }) => scanRoot(missed, configFiles, multiGlob),
    nodes: (file, _options, { executor, nxExecutor, targetName, isProject, readJson, unregistered }, prepared) => {
        const root = posix.dirname(file);
        const readBridged = () => filterBridged(posix.basename(file) === 'project.json' ? Option.getOrUndefined(readJson(file, ProjectTargets))?.targets : Option.getOrUndefined(readJson(file, PackageTargets))?.nx?.targets);
        if (file !== prepared.rootFile) {
            if (!isProject(root)) {
                return unregistered(root);
            }
            const sources = root === '.' ? Array.dedupe([escapeGlob(file), 'package.json']) : [escapeGlob(file)];
            const bridged = readBridged();
            return Record.isEmptyRecord(bridged) ? { sources } : { projects: { [root]: { targets: bridged } }, sources };
        }
        const bridged = readBridged();
        const locking = (...mode: readonly string[]): readonly Array.NonEmptyReadonlyArray<string>[] => [[], ...prepared.environments.map((environment) => ['--env', environment] as const)].map((envFlag): Array.NonEmptyReadonlyArray<string> => ['mise', ...envFlag, 'lock', ...mode]);
        const upgradeMiseName = targetName('upgrade', 'mise');
        const upgradeDependsOnTarget = upgradeMiseName.startsWith('upgrade--') ? `upgrade--!(${escapeGlob(upgradeMiseName.slice('upgrade--'.length))})` : 'upgrade--*';
        const targets = [
            { verb: 'clean', target: { inputs: [] } },
            ...Record.collect(bridged, (name, target) => ({ name, target })),
            ...(prepared.miseConfig !== undefined && prepared.miseDir !== undefined
                ? [
                      {
                          verb: 'check',
                          tool: 'mise',
                          technology: 'mise',
                          target: {
                              executor: nxExecutor('run'),
                              options: { commands: locking('--check') },
                              cache: true,
                              inputs: miseInputs(prepared.miseDir),
                              metadata: {
                                  description: `Reports tool rows of ${prepared.miseConfig} and each locked environment that their lock lacks for a locked platform`,
                                  help: { command: 'mise lock --help', example: { args: ['--check'] } },
                              },
                          },
                      },
                      {
                          verb: 'fix',
                          merge: true,
                          technology: 'mise',
                          target: {
                              executor: nxExecutor('run'),
                              options: { commands: locking() },
                              inputs: [],
                              metadata: {
                                  description: 'Writes the lock rows check--mise reports, moving no pinned version',
                                  help: { command: 'mise lock --help', example: { args: ['--platform', 'linux-x64'] } },
                              },
                          },
                      },
                      {
                          verb: 'upgrade',
                          tool: 'mise',
                          technology: 'mise',
                          target: {
                              executor: executor('upgrade'),
                              dependsOn: [{ projects: '*', target: upgradeDependsOnTarget, params: 'forward' as const }],
                              options: {
                                  environments: [...prepared.environments],
                                  ...(prepared.miseLock !== undefined && { miseLock: prepared.miseLock }),
                                  ...(prepared.hkConfig !== undefined && { hkConfig: prepared.hkConfig }),
                              },
                              inputs: [],
                              metadata: {
                                  description: 'Moves every mise tool and locked environment to its newest release after every other upgrade target and keeps hk.pkl synced',
                                  help: { command: 'mise upgrade --help', example: { options: { dryRun: true } } },
                              },
                          },
                      },
                  ]
                : []),
            ...(prepared.hasActions
                ? [
                      {
                          verb: 'upgrade',
                          tool: 'jactionlint',
                          technology: 'github-actions',
                          target: {
                              executor: nxExecutor('upgrade'),
                              options: { commands: [{ apply: ['jactionlint', 'update', '--apply'], preview: ['jactionlint', 'update', '--diff'] }] },
                              inputs: ['{projectRoot}/.github/**/*', '{projectRoot}/**/action.{yml,yaml}'],
                              metadata: {
                                  description: 'Moves external actions and reusable workflows to their newest release, keeping commit pins and version comments',
                                  help: { command: 'jactionlint update --help', example: { options: { dryRun: true } } },
                              },
                          },
                      },
                  ]
                : []),
        ];
        const technologies = [...(prepared.miseConfig === undefined ? [] : ['mise']), ...(prepared.hasActions ? ['github-actions'] : [])];
        return {
            projects: {
                '.': {
                    ...(technologies.length > 0 && { metadata: { technologies } }),
                    clean: {
                        ...(prepared.miseConfig !== undefined && { commands: [['mise', 'prune', '--yes']], cacheCommands: [['mise', 'cache', 'clear']] }),
                        folders: [{ variable: 'ARTIFACTS_DIR' }],
                        cacheFolders: [{ variable: 'CACHE_DIR' }],
                        parallelism: false,
                        metadata: {
                            description:
                                prepared.miseConfig === undefined ? 'Empties ARTIFACTS_DIR, and under configuration cache empties CACHE_DIR before resetting Nx' : 'Prunes unused mise tool versions and empties ARTIFACTS_DIR, and under configuration cache clears the mise cache and empties CACHE_DIR before resetting Nx',
                            help: { command: prepared.miseConfig === undefined ? 'nx reset --help' : 'mise prune --help', example: { options: { dryRun: true } } },
                        },
                    },
                    targets,
                },
            },
            sources: [escapeGlob(file), ...ROOT_GLOBS],
        };
    },
    hooks: {
        postTasksExecution: afterRun,
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
