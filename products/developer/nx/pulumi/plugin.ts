import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { evaluate } from '@rasm/nx/evaluate';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { PulumiProject } from '#/project';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNS = {
    install: { args: ['install'], afterBuild: true, describe: (stacks: string) => `Applies ${stacks} on the local machine` },
    deploy: { args: ['deploy'], afterBuild: true, parallelism: false, describe: (stacks: string) => `Applies ${stacks} in the cloud` },
    'dry-run': { args: ['deploy', '--operation=preview'], afterBuild: false, describe: (stacks: string) => `Previews ${stacks} in the cloud, failing on any change once the stack's last update ran at the clean HEAD` },
};

const PACKAGES_INPUT = { json: posix.join('{projectRoot}', PulumiProject.file), fields: ['packages'] };

// --- [MODELS] --------------------------------------------------------------------------

const Commands = Schema.Struct({ name: Schema.String, bin: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.String)])) });

const Manifest = Schema.fromJsonString(PulumiProject.Package.mapFields((fields) => ({ ...fields, ...Struct.pick(Commands.fields, ['bin']), name: Schema.optionalKey(Schema.String), ...NxWorkspace.Dependencies.fields })));
const decodeLink = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['link:', Schema.String]));

const ClosureReply = Schema.Struct({ needsSelfBuild: Schema.Boolean, needsDepBuild: Schema.Boolean, packages: Schema.Array(Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/package.json',
    technology: 'pulumi',
    options: Schema.Struct({}),
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, configFiles, isProject, input, targetName, readJson, readProjectName, glob } = context;
        const manifests = yield* Effect.forEach(
            configFiles.filter((file) => isProject(posix.dirname(file))).toSorted(Order.String),
            Effect.fnUntraced(function* (file: string) {
                const root = posix.dirname(file);
                const project = posix.join(root, PulumiProject.file);
                const manifest = yield* NxWorkspace.decodeFile(Manifest, file, { root: workspaceRoot });
                const pulumi = yield* NxWorkspace.decodeOptionalFile(PulumiProject.Document, project, { root: workspaceRoot });
                return { ...manifest, file, root, project, pulumi };
            }),
            { concurrency: 'unbounded' },
        );
        const workspacePackages = Record.fromEntries(manifests.flatMap(({ name, root }) => Array.fromNullishOr(name).map((held) => [held, join(workspaceRoot, root)] as const)));
        const jsonCache: NonNullable<Parameters<typeof NxWorkspace.readTsconfigEmit>[2]> = new Map();
        const inspect = Effect.fnUntraced(function* (root: string, entry: string, { seeds = [], generated = [], ...task }: { readonly seeds?: readonly string[]; readonly sdksRoot?: string; readonly generated?: readonly string[] } = {}) {
            const projectRoot = join(workspaceRoot, root);
            const closure = yield* evaluate({ worker: import.meta.resolve('#/worker'), reply: ClosureReply, source: { workspaceRoot, file: entry }, task: { ...task, projectRoot, workspacePackages, generated } });
            const found = NxWorkspace.findPackages({ workspaceRoot, file: entry, specifiers: seeds, loaded: closure.loaded, ...(generated.length > 0 && { generated: { root: projectRoot, names: generated } }) });
            const config = NxWorkspace.configInputs({ workspaceRoot, root, input: input(root), loaded: closure.loaded, packages: Array.dedupe([...closure.packages, ...found.packages]), jsonCache });
            return { closure, config, installed: found.installed };
        });
        const programs = manifests.flatMap(({ bin, nx, pulumi, ...manifest }) => {
            const commands = Predicate.isString(bin) ? [bin] : Record.values(bin ?? {});
            return Predicate.isTupleOf(commands, 1) ? Option.toArray(pulumi).map(({ packages }) => ({ ...manifest, ...nx.metadata.pulumi, packages, entry: posix.join(manifest.root, commands[0]), projectName: readProjectName(manifest.root) })) : [];
        });
        const requested = new Set(missed);
        const programFiles = new Set(programs.map(Struct.get('file')));
        const hosting = programs.flatMap(({ file, hosts }) => Array.fromNullishOr(hosts).map((held) => ({ programFile: file, hosts: held })));
        const matched = new Set(Array.isReadonlyArrayNonEmpty(hosting) ? (yield* glob(hosting.map(({ hosts }) => `**/${escapeGlob(hosts)}`))).flat() : []);
        const hostedCandidates = manifests
            .filter(({ file }) => requested.has(file) && !programFiles.has(file))
            .flatMap(({ file, root }) => Array.fromNullishOr(hosting.find(({ hosts }) => matched.has(posix.join(root, hosts)))).map(({ programFile, hosts }) => ({ file, root, hosts, configFile: posix.join(root, hosts), programFile })));
        const needed = new Set([...missed, ...hostedCandidates.map(Struct.get('programFile'))]);
        const evaluated = yield* Effect.forEach(
            programs.filter(({ file }) => needed.has(file)),
            Effect.fnUntraced(function* ({ root, entry, ...program }) {
                const compilers = Array.findFirst(NxWorkspace.ancestorsOrSelf(root), (folder) => {
                    const at = join(workspaceRoot, folder, 'package.json');
                    return Option.liftPredicate(
                        Option.toArray(readJson(at, NxWorkspace.Dependencies))
                            .flatMap((held) => NxWorkspace.Dependencies.names(held, ['dependencies', 'devDependencies']))
                            .flatMap((name) => Array.fromNullishOr(NxWorkspace.findManifest(name, at)).flatMap((installed) => Option.toArray(readJson(installed, Commands)).map((stated) => ({ name, installed, stated }))))
                            .filter(({ stated }) => (Predicate.isString(stated.bin) ? posix.basename(stated.name) === 'tsc' : Record.has(stated.bin ?? {}, 'tsc'))),
                        Array.isReadonlyArrayNonEmpty,
                    );
                }).pipe(Option.getOrElse(Array.empty));
                const sdkPaths = new Set(Record.keys(program.packages).map((name) => posix.join(PulumiProject.sdks, name, PulumiProject.language)));
                const generated = Array.dedupe(Struct.keys(NxWorkspace.Dependencies.fields).flatMap((section) => Record.keys(Record.filter(program[section], (range) => Option.exists(decodeLink(range), ([, path]) => sdkPaths.has(NxWorkspace.normalizeRoot(path)))))));
                const inspected = yield* inspect(root, entry, { seeds: ['@pulumi/pulumi'], sdksRoot: join(workspaceRoot, root, PulumiProject.sdks), generated });
                const hosted = yield* Effect.forEach(
                    hostedCandidates.filter(({ programFile }) => programFile === program.file),
                    (host) => Effect.map(inspect(host.root, host.configFile), (own) => ({ ...host, ...own })),
                    { concurrency: 'unbounded' },
                );
                return { ...program, ...inspected, root, entry, compilers, hosted, installed: Array.dedupe([...inspected.installed, ...compilers.map(Struct.get('installed'))]) };
            }),
            { concurrency: 'unbounded' },
        );
        const runs = ({
            root,
            entry,
            stacks,
            flags,
            inputs,
            before,
            after,
            ordered,
        }: {
            readonly root: string;
            readonly entry: string;
            readonly stacks: string;
            readonly flags: readonly string[];
            readonly inputs: NonNullable<TargetConfiguration['inputs']>;
            readonly before: NonNullable<TargetConfiguration['dependsOn']>;
            readonly after: (verb: keyof typeof RUNS) => NonNullable<TargetConfiguration['dependsOn']>;
            readonly ordered: NonNullable<TargetConfiguration['inputs']>;
        }) =>
            Record.collect(RUNS, (verb, { args, afterBuild, describe, ...configured }) => ({
                verb,
                target: {
                    executor: 'nx:run-commands',
                    options: { command: ['node', posix.relative(root, entry), ...args, ...flags], cwd: root },
                    cache: false,
                    dependsOn: [...before, ...(afterBuild ? after(verb) : [])],
                    inputs: [...inputs, ...(afterBuild ? ordered : [])],
                    ...configured,
                    metadata: { description: describe(stacks) },
                } satisfies TargetConfiguration,
            }));
        const build = targetName('build');
        const codegen = targetName('codegen');
        const definitions = {
            ...Record.fromIterableWith(
                evaluated.filter(({ file }) => requested.has(file)),
                (program) => [
                    program.file,
                    {
                        projects: {
                            [program.root]: {
                                clean: {
                                    cacheCommands: [['pulumi', 'plugin', 'rm', '--all', '--yes'] as const],
                                    metadata: {
                                        description: 'Under configuration cache, removes every plugin the Pulumi CLI downloaded, keeping local stacks, backups, and history',
                                        help: Plugin.help('pulumi plugin rm --help'),
                                    },
                                },
                                targets: [
                                    ...(Record.isEmptyRecord(program.packages)
                                        ? []
                                        : [
                                              {
                                                  verb: 'codegen',
                                                  target: {
                                                      executor: context.executor('codegen'),
                                                      options: { packages: program.packages },
                                                      cache: true,
                                                      inputs: [PACKAGES_INPUT, { runtime: 'pulumi version' }, { externalDependencies: ['@pulumi/pulumi', '@types/node', ...program.compilers.map(Struct.get('name'))] }],
                                                      outputs: [posix.join('{projectRoot}', PulumiProject.sdks)],
                                                      metadata: { description: `Generates and compiles a Node SDK per ${PulumiProject.file} packages row into ${PulumiProject.sdks}/<name>/${PulumiProject.language}` },
                                                  } satisfies TargetConfiguration,
                                              },
                                              ...['check', 'fix', ...(program.closure.needsSelfBuild ? ['build'] : [])].map((verb) => ({ verb, technology: null, target: { dependsOn: ['...', codegen] } })),
                                          ]),
                                    ...(Record.isEmptyRecord(program.packages) && Record.isEmptyRecord(program.assets)
                                        ? []
                                        : [
                                              context.upgrade({
                                                  options: { commands: [{ executor: context.executor('upgrade'), options: {} }] },
                                                  parallelism: false,
                                                  inputs: [PACKAGES_INPUT, { json: '{projectRoot}/package.json', fields: ['nx.metadata.pulumi.assets'] }],
                                                  description: `Upgrades Pulumi package and Terraform provider versions in ${PulumiProject.file}, and GitHub release asset digests in package.json`,
                                                  help: `${context.exec()} nx run --help`,
                                              }),
                                          ]),
                                    ...runs({
                                        root: program.root,
                                        entry: program.entry,
                                        stacks: `the ${program.projectName} Pulumi stacks`,
                                        flags: [],
                                        inputs: NxWorkspace.joinInputs([NxWorkspace.fileset(program.file), NxWorkspace.fileset(program.project), ...program.closure.loaded.map((at) => NxWorkspace.fileset(at)), ...program.config.inputs]),
                                        before: [codegen, ...(program.closure.needsSelfBuild ? [build] : []), ...(program.closure.needsDepBuild ? [`^${build}`] : [])],
                                        after: (verb) => [`^${targetName(verb)}`],
                                        ordered: [],
                                    }),
                                ],
                            },
                        },
                        sources: Array.dedupe([program.file, program.project, program.entry, ...program.closure.loaded, ...program.config.tsconfigs].map(escapeGlob)),
                        installed: program.installed,
                    },
                ],
            ),
            ...Record.fromIterableWith(
                evaluated.flatMap((program) => program.hosted.map((host) => ({ ...host, program }))),
                ({ file, root, hosts, configFile, closure, config, installed, program }) => {
                    const projects = [program.projectName];
                    const programInput = input(program.root);
                    return [
                        file,
                        {
                            projects: {
                                [root]: {
                                    targets: runs({
                                        root,
                                        entry: program.entry,
                                        stacks: `the ${readProjectName(root)} hosting stack of ${program.projectName}`,
                                        flags: [`--config=${hosts}`],
                                        inputs: NxWorkspace.joinInputs([
                                            NxWorkspace.fileset(file),
                                            NxWorkspace.fileset(configFile),
                                            ...closure.loaded.map((at) => NxWorkspace.fileset(at)),
                                            ...config.inputs,
                                            NxWorkspace.fileset(program.file),
                                            NxWorkspace.fileset(program.project),
                                            ...program.closure.loaded.map((at) => NxWorkspace.fileset(at)),
                                            { input: programInput, projects, dependencies: true },
                                            ...program.config.inputs.filter((item) => item !== `^${programInput}`),
                                        ]),
                                        before: [{ projects, target: codegen }],
                                        after: (verb) => [build, `^${targetName(verb)}`, ...(verb === 'install' ? [{ projects, target: targetName(verb) }] : [])],
                                        ordered: [{ dependentTasksOutputFiles: '**/*' }],
                                    }),
                                },
                            },
                            sources: Array.dedupe([file, configFile, ...closure.loaded, ...config.tsconfigs, program.file, program.project, posix.join(program.root, 'project.json'), program.entry, ...program.closure.loaded, ...program.config.tsconfigs]).map(escapeGlob),
                            installed: Array.dedupe([...installed, ...program.installed]),
                        },
                    ];
                },
            ),
        };
        const configNames = Array.dedupe(hosting.map(Struct.get('hosts')));
        return (file: string) => {
            const root = posix.dirname(file);
            return definitions[file] ?? (isProject(root) ? { sources: Array.dedupe([file, posix.join(root, 'project.json'), ...configNames.map((name) => posix.join(root, name)), ...programFiles].map(escapeGlob)), listings: [`**/${PulumiProject.file}`] } : context.unregistered(root));
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
