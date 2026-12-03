import { posix } from 'node:path';
import { type CreateNodesResultArray, escapeGlob, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { type PackageJson, quoteShellArg } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { joinShellArgs } from '@rasm/nx/runtime';
import { Array, Effect, Graph, Predicate, Record, Result, Schema, String, UndefinedOr } from 'effect';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import { exports as resolveExports } from 'resolve.exports';

// --- [MODELS] --------------------------------------------------------------------------

const Package = Schema.Struct({ source: Schema.NonEmptyString, version: Schema.NonEmptyString, parameters: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const Pulumi = Schema.Struct({
    hosts: Schema.optionalKey(Schema.Union([Schema.NonEmptyString, Schema.Struct({ config: Schema.NonEmptyString, buildTargetName: Schema.optionalKey(Schema.NonEmptyString) })])),
    packages: Schema.Record(Schema.NonEmptyString, Package).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    assets: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});
const Compiler = Schema.Struct({ options: Schema.Struct({ compiler: Schema.String, patches: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/package.json', Schema.Struct({}), function* (files, _settings, { exec, forEach, isProject, input, nxJsonConfiguration, workspaceRoot }) {
    const [compilers = ['typescript']] = Array.filterMap(nxJsonConfiguration.plugins ?? [], (row) => Result.map(Schema.decodeUnknownResult(Compiler)(row), ({ options }) => [options.compiler, ...options.patches]));
    const rows = yield* forEach(
        files.filter((file) => isProject(posix.dirname(file))),
        Effect.fnUntraced(function* (file) {
            const root = posix.dirname(file);
            const { name = root, bin, exports, main, dependencies, devDependencies, nx } = readJsonFile<Partial<PackageJson>>(posix.join(workspaceRoot, file));
            const { hosts, ...pulumi } = yield* Schema.decodeUnknownEffect(Pulumi)(nx?.metadata?.['pulumi'] ?? {});
            return { file, root, name, exports: exports ?? main ?? 'index.js', commands: Predicate.isString(bin) ? [bin] : Object.values(bin ?? {}), dependencies: { ...dependencies, ...devDependencies }, hosts: Predicate.isString(hosts) ? { config: hosts } : hosts, ...pulumi };
        }),
    );
    const manifests = rows.map(([, manifest]) => manifest);
    const edges = Array.cartesian(manifests, manifests).filter(([dependent, { name }]) => name in dependent.dependencies);
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: manifests.map((data, index) => ({ index, data })), edges: edges.map(([dependent, dependency], index) => ({ index, source: manifests.indexOf(dependent), target: manifests.indexOf(dependency), data: undefined })) });
    const exportGlobs = ({ root, name, exports }: (typeof manifests)[number]) => {
        const subpaths = ['.', ...(Predicate.isString(exports) ? [] : Record.keys(exports).filter(String.startsWith('.')))];
        const paths = subpaths.flatMap((subpath) => UndefinedOr.liftThrowable(resolveExports)({ name, exports }, subpath) ?? []);
        return paths.map((path) => posix.join(root, path).split('*').map(escapeGlob).join('{*,*/**/*}'));
    };
    const programs = manifests
        .filter(({ dependencies, commands }) => '@pulumi/pulumi' in dependencies && commands.length === 1)
        .map((program) => {
            const { root, commands, packages, assets } = program;
            const entry = posix.join(root, ...commands);
            const dependencies = graph.pipe(Graph.dfs({ start: [manifests.indexOf(program)] }), Graph.values, Array.fromIterable).filter((dependency) => dependency !== program);
            const removal = ['pulumi', 'plugin', 'rm', '--all', '--yes'];
            const table = { json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.packages'] };
            const targets: Readonly<Record<string, TargetConfiguration>> = {
                'clean--pulumi': {
                    configurations: { cache: { commands: [removal] } },
                    metadata: { description: `Under configuration cache, removes every plugin the Pulumi CLI downloaded into its home with ${joinShellArgs(removal)}, keeping the stacks, backups, and history of its local backend, which are state`, help: { command: 'pulumi plugin rm --help', example: { args: [] } } },
                },
                ...(!Record.isEmptyRecord(packages) && {
                    'codegen--pulumi': {
                        executor: 'nx:run-commands',
                        options: {
                            commands: Record.toEntries(packages).flatMap(([name, { source, version, parameters }]) => [
                                joinShellArgs(['pulumi', 'package', 'gen-sdk', `${source}@${version}`, '--language', 'nodejs', '--local', '--out', posix.join('sdks', name), '--', ...parameters]),
                                `cd ${quoteShellArg(posix.join('sdks', name, 'nodejs'))} && node scripts/postinstall.js`,
                            ]),
                            cwd: root,
                            parallel: false,
                        },
                        cache: true,
                        inputs: [table, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...compilers] }],
                        outputs: ['{projectRoot}/sdks'],
                        metadata: { description: 'Generates the Node SDK of each package nx.metadata.pulumi.packages names into sdks/<name>/nodejs with pulumi package gen-sdk --local, then compiles it with the scripts/postinstall.js it holds' },
                    },
                }),
                ...(!Record.isEmptyRecord({ ...packages, ...assets }) && { 'upgrade--pulumi': { inputs: [{ ...table, fields: [...table.fields, 'nx.metadata.pulumi.assets'] }], metadata: { help: { command: `${exec} nx run --help`, example: { options: { dryRun: true } } } } } }),
            };
            return { ...program, entry, globs: new Set([escapeGlob(entry), ...dependencies.flatMap(exportGlobs)]), targets };
        });
    const patterns = programs.flatMap(({ globs, hosts }) => [...globs, ...Array.fromNullishOr(hosts).map(({ config }) => `**/${config}`)]);
    const matches = yield* Effect.promise(() => multiGlobWithWorkspaceContext(workspaceRoot, patterns));
    const tracked = new Set(matches.flat());
    const untracked = new Set(patterns.filter((_, index) => matches[index]?.length === 0));
    const configurations = { release: { args: '--production' }, converged: { args: '--expect-no-changes' } };
    return manifests.flatMap(({ file, root }) =>
        Array.fromNullishOr(programs.find((program) => program.root === root) ?? programs.find(({ hosts }) => hosts !== undefined && tracked.has(posix.join(root, hosts.config)))).map(({ root: folder, name, entry, globs, hosts, targets }): CreateNodesResultArray[number] => {
            const hosted = root !== folder;
            const projects = [`directory:${escapeGlob(folder)}`];
            const named = input(root);
            const program = { input: input(folder), projects };
            const inputs = [named, `^${named}`, ...(hosted ? [program, { ...program, dependencies: true as const }] : [])];
            const builds = hosted ? [hosts?.buildTargetName ?? 'build--*'] : [...(tracked.has(entry) ? [] : ['build--*']), ...(untracked.isDisjointFrom(globs) ? [] : ['^build--*'])];
            const order = (verb: string) => [...builds, `^${verb}--*`, ...(hosted ? [{ projects, target: `${verb}--*` }] : [])];
            const run = (args: string, dependsOn: ReturnType<typeof order> = []): TargetConfiguration => {
                const command = `${joinShellArgs(['node', posix.relative(root, entry)])} ${args}`;
                return {
                    command,
                    options: { cwd: root },
                    dependsOn: [hosted ? { projects, target: 'codegen--*' } : 'codegen--*', ...dependsOn],
                    parallelism: false,
                    inputs: [...inputs, ...(hosted && dependsOn.length > 0 ? [{ dependentTasksOutputFiles: '**/*' }] : [])],
                    metadata: { description: `Runs the Pulumi Automation API program ${hosted ? `${name} for the project` : 'of the project'} with ${command}` },
                };
            };
            const runs = { 'install--pulumi': run('install', order('install')), 'deploy--pulumi': { ...run('deploy', order('deploy')), configurations }, 'dry-run--pulumi': { ...run('deploy --operation=preview'), configurations } };
            return [file, { projects: { [root]: { metadata: { technologies: ['pulumi'] }, targets: { ...(hosted ? {} : targets), ...runs } } } }];
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
