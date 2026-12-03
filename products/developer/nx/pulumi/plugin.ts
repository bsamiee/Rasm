import { posix } from 'node:path';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext, type CreateNodesResult, escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { combineGlobPatterns, getFilesInDirectoryUsingContext, globWithWorkspaceContext, quoteShellArg } from '@nx/devkit/internal';
import { aggregated, anchored, executors, inferring, line, manifested, namedInput, type Verbs } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Option, Predicate, pipe, Record, Schema, String } from 'effect';
import { exports as resolved } from 'resolve.exports';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXECUTORS = executors(plugin.name, collection.executors);
const REMOVED = ['pulumi', 'plugin', 'rm', '--all', '--yes'];
const CLEAN: TargetConfiguration = {
    configurations: { cache: { commands: [REMOVED] } },
    metadata: { description: `Under configuration cache, removes every plugin the Pulumi CLI downloaded into its home with ${REMOVED.join(' ')}, keeping the stacks, backups, and history of its local backend, which are state`, help: { command: 'pulumi plugin rm --help', example: { args: [] } } },
};
const STACKED = { release: { args: '--production' }, converged: { args: '--expect-no-changes' } } as const;
const VERBS = {
    install: { args: ['install'], ordered: true, configurations: {} },
    deploy: { args: ['deploy'], ordered: true, configurations: STACKED },
    'dry-run': { args: ['deploy', '--operation=preview'], ordered: false, configurations: STACKED },
} as const;
const SDK = { folder: 'sdks', language: 'nodejs', dependencies: ['@pulumi/pulumi', '@types/node'], compilers: ['typescript'] } as const;
const TABLE = 'nx.metadata.pulumi.packages';
const ASSETS = 'nx.metadata.pulumi.assets';
const RELEASE = /^https:\/\/github\.com\/(?<repository>[^/]+\/[^/]+)\/releases\/download\/(?<tag>[^/]+)\/(?<asset>[^/]+)$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Dependencies = Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Package = Schema.Struct({ source: Schema.NonEmptyString, version: Schema.NonEmptyString, parameters: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const Asset = Schema.Struct({ url: Schema.String.check(Schema.isPattern(RELEASE)), digest: Schema.String.check(Schema.isPattern(/^sha256:[\da-f]{64}$/u)) });
const Hosts = Schema.Union([Schema.NonEmptyString, Schema.Struct({ config: Schema.NonEmptyString, buildTarget: Schema.NonEmptyString })]).annotate({
    description: 'A config file at the hosted project root and the build target install and deploy consume. A config file name alone runs all hosted builds.',
});
const Compiling = Schema.Struct({ options: Schema.Struct({ compiler: Schema.String, patches: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }) });
const Manifest = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.OptionFromOptionalKey(Schema.String),
        bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])),
        exports: Schema.optionalKey(Schema.Unknown),
        main: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
        dependencies: Dependencies,
        devDependencies: Dependencies,
        nx: Schema.optionalKey(
            Schema.Struct({
                metadata: Schema.optionalKey(Schema.Struct({ pulumi: Schema.optionalKey(Schema.Struct({ hosts: Schema.optionalKey(Hosts), packages: Schema.optionalKey(Schema.Record(Schema.NonEmptyString, Package)), assets: Schema.optionalKey(Schema.Record(Schema.NonEmptyString, Asset)) })) })),
            }),
        ),
    }),
).annotate({
    description:
        "The name, bin, exports, main, dependencies, and nx.metadata.pulumi hosts, packages, and assets of a package.json: a package depending on @pulumi/pulumi with one bin is a Pulumi Automation API program, a workspace package holding the hosts config at its root runs the program, packages names each SDK the program generates in Pulumi.yaml's packages form, assets names each GitHub release asset the program downloads by its URL and sha256 digest, and the files exports or main name are what Node loads of a workspace package the program imports",
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const nodes = Effect.fnUntraced(function* (files: readonly string[], context: CreateNodesContext) {
    const fs = yield* FileSystem.FileSystem;
    const anchor = anchored(context.workspaceRoot);
    const compilers = Option.match(
        Array.findFirst(context.nxJsonConfiguration.plugins ?? [], (row) => Schema.decodeUnknownOption(Compiling)(row)),
        { onNone: () => SDK.compilers, onSome: ({ options }) => [options.compiler, ...options.patches] },
    );
    const [rows, failures] = yield* Effect.partition(
        files.filter((file) => posix.basename(file) === 'package.json' && anchor.holds(posix.dirname(file))),
        (file) => fs.readFileString(posix.join(context.workspaceRoot, file)).pipe(Effect.flatMap(Schema.decodeEffect(Manifest)), Effect.mapBoth({ onFailure: (error): [string, Error] => [file, error], onSuccess: (manifest) => [file, manifest] as const })),
        { concurrency: 'unbounded' },
    );
    const packages = Record.fromEntries(Array.getSomes(rows.map(([file, manifest]) => Option.map(manifest.name, (name) => [name, { folder: posix.dirname(file), manifest }] as const))));
    const programs = pipe(
        packages,
        Record.filter(({ manifest: { dependencies, devDependencies } }) => '@pulumi/pulumi' in { ...dependencies, ...devDependencies }),
        Record.map(({ folder, manifest: { bin, nx } }, program) => {
            const commands = Predicate.isString(bin) ? [bin] : Object.values(bin ?? {});
            const hosts = nx?.metadata?.pulumi?.hosts;
            return Option.map(Option.liftPredicate(commands, Predicate.isTupleOf(1)), ([entry]) => ({
                program,
                folder,
                entry: posix.join(folder, entry),
                hosts: Option.fromUndefinedOr(Predicate.isString(hosts) ? { config: hosts, buildTarget: undefined } : hosts),
                sdks: Record.toEntries(nx?.metadata?.pulumi?.packages ?? {}),
                pinned: !Record.isEmptyRecord({ ...nx?.metadata?.pulumi?.packages, ...nx?.metadata?.pulumi?.assets }),
            }));
        }),
        Record.getSomes,
    );
    const declared = (name: string) => Record.keys({ ...packages[name]?.manifest.dependencies, ...packages[name]?.manifest.devDependencies });
    const reached = (names: readonly string[], seen: ReadonlySet<string>): readonly string[] =>
        Array.match(Array.dedupe(names.filter((name) => !seen.has(name) && Record.has(packages, name))), { onEmpty: Array.empty, onNonEmpty: (fresh) => [...fresh, ...reached(fresh.flatMap(declared), new Set([...seen, ...fresh]))] });
    const imported = Record.map(programs, (_entry, name) => reached(declared(name), new Set([name])));
    const folders = new Set([
        ...Record.values(programs).map(({ entry }) => posix.dirname(entry)),
        ...Record.values(imported)
            .flat()
            .flatMap((name) => Array.fromNullishOr(packages[name]?.folder)),
    ]);
    const tracked = new Set((yield* Effect.forEach(folders, (folder) => Effect.promise(() => getFilesInDirectoryUsingContext(context.workspaceRoot, folder)), { concurrency: 'unbounded' })).flat());
    const exported = Record.map(packages, ({ folder, manifest: { exports, main } }, name) => {
        const entry = Option.liftThrowable((subpath: string) => resolved({ name, exports }, subpath) ?? []);
        const subpaths = ['.', ...(Predicate.isObject(exports) ? Record.keys(exports).filter(String.startsWith('.')) : [])];
        const loaded = exports === undefined ? [main ?? 'index.js'] : subpaths.flatMap((subpath) => Option.getOrElse(entry(subpath), Array.empty<string>));
        return loaded.map((at) => posix.join(folder, at));
    });
    const present = (at: string) => {
        const [head = '', tail = ''] = at.split('*');
        return at.includes('*') ? [...tracked].some((file) => file.startsWith(head) && file.endsWith(tail)) : tracked.has(at);
    };
    const built = Record.map(imported, (names) => !names.flatMap((name) => exported[name] ?? []).every(present));
    const hosting = Array.getSomes(Record.values(programs).map((host) => Option.map(host.hosts, ({ config }) => [config, host] as const)));
    const patterns = hosting.map(([at]) => `**/${at}`);
    const found = new Set(Array.isReadonlyArrayNonEmpty(patterns) ? yield* Effect.promise(() => globWithWorkspaceContext(context.workspaceRoot, patterns)) : []);
    const selected = Array.getSomes(
        rows.map(([file, { name }]) => {
            const root = posix.dirname(file);
            const runs = Option.firstSomeOf([Option.flatMapNullishOr(name, (own) => programs[own]), Array.findFirst(hosting, ([at, host]) => (found.has(posix.join(root, at)) ? Option.some(host) : Option.none()))]);
            return Option.map(runs, (program) => ({ ...program, root, file }));
        }),
    );
    const stated = yield* Effect.forEach(selected, ({ root }) => manifested(context.workspaceRoot, root), { concurrency: 'unbounded' });
    const results = Array.zipWith(selected, stated, ({ root, file, program, entry, folder, hosts, sdks, pinned }, held): readonly [string, CreateNodesResult] => {
        const [named, ran, hosted] = [namedInput(root, context), namedInput(folder, context), root !== folder];
        const hostBuild = hosted ? Option.getOrUndefined(hosts)?.buildTarget : undefined;
        const projects = [`directory:${escapeGlob(folder)}`];
        const table = { json: '{projectRoot}/package.json', fields: [TABLE] };
        const packaged: Verbs = {
            ...(Array.isReadonlyArrayNonEmpty(sdks)
                ? {
                      codegen: {
                          pulumi: {
                              executor: 'nx:run-commands',
                              options: {
                                  commands: sdks.flatMap(([name, { source, version, parameters }]) => [
                                      line(['pulumi', 'package', 'gen-sdk', `${source}@${version}`, '--language', SDK.language, '--local', '--out', posix.join(SDK.folder, name), '--', ...parameters]),
                                      `cd ${quoteShellArg(posix.join(SDK.folder, name, SDK.language))} && node scripts/postinstall.js`,
                                  ]),
                                  cwd: root,
                                  parallel: false,
                              },
                              cache: true,
                              inputs: [table, { runtime: 'pulumi version' }, { externalDependencies: [...SDK.dependencies, ...compilers] }],
                              outputs: [posix.join('{projectRoot}', SDK.folder)],
                              metadata: { description: `Generates the Node SDK of each package ${TABLE} names into ${SDK.folder}/<name>/${SDK.language} with pulumi package gen-sdk --local, then compiles it with the scripts/postinstall.js it holds` },
                          },
                      },
                  }
                : {}),
            ...(pinned
                ? {
                      upgrade: {
                          pulumi: {
                              executor: EXECUTORS.upgrade,
                              inputs: [{ ...table, fields: [TABLE, ASSETS] }, { externalDependencies: [] }],
                              metadata: {
                                  description: `Moves each package ${TABLE} names to the newest release of its Pulumi plugin, the Terraform provider it bridges to the newest version its registry lists, and each release asset ${ASSETS} names to the same asset of the newest release of its GitHub repository with that asset's digest, prereleases included`,
                                  help: { command: `${anchor.exec} nx run --help`, example: { options: { dryRun: true } } },
                              },
                          },
                      },
                  }
                : {}),
        };
        const written = Record.keys(packaged['codegen'] ?? {}).map((tool) => `codegen--${tool}`);
        const generated = hosted ? written.map((target) => ({ projects, target })) : ['codegen--*'];
        const buildEntry = !tracked.has(entry);
        const builds = hosted ? [hostBuild ?? 'build--*'] : [...(buildEntry ? ['build--*'] : []), ...(buildEntry || built[program] === true ? ['^build--*'] : [])];
        const verbs = Record.map(VERBS, ({ args, ordered, configurations }, verb): Readonly<Record<string, TargetConfiguration>> => {
            const command = line(['node', posix.relative(root, entry), ...args]);
            return {
                pulumi: {
                    command,
                    options: { cwd: root },
                    configurations,
                    dependsOn: ordered ? [...generated, ...builds, `^${verb}--*`, ...(hosted ? [{ projects, target: `${verb}--*` }] : [])] : generated,
                    parallelism: false,
                    inputs: [
                        named,
                        `^${named}`,
                        ...(hosted
                            ? [
                                  { input: ran, projects },
                                  { input: ran, projects, dependencies: true as const },
                              ]
                            : []),
                        ...(ordered && hostBuild !== undefined ? [{ dependentTasksOutputFiles: '**/*' }] : []),
                        { externalDependencies: [] },
                    ],
                    metadata: { description: `Runs the Pulumi Automation API program ${hosted ? `${program} for the project` : 'of the project'} with ${command}` },
                },
            };
        });
        return [file, { projects: { [root]: { root, metadata: { technologies: ['pulumi'] }, targets: aggregated({ ...(hosted ? {} : { clean: { pulumi: CLEAN }, ...packaged }), ...verbs }, held, 'pulumi', anchor) } } }];
    });
    return yield* failures.length === 0 ? Effect.succeed(results) : Effect.fail(new AggregateCreateNodesError(failures, results));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    combineGlobPatterns(['**/package.json', '**/project.json']),
    inferring(Schema.Struct({}), run, function* (files, _settings, context) {
        return yield* nodes(files, context);
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { ASSETS, createNodes, Manifest, RELEASE, TABLE };
