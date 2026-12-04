import { join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { type CreateNodesResultArray, DependencyType, type RawProjectGraphDependency, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { combineGlobPatterns, findProjectForPath, globWithWorkspaceContext, type PackageJson, quoteShellArg } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { Array, Effect, FileSystem, Graph, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { UNREAL } from '#/engine';
import { HOSTS, route } from '#/host-packages';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    storeCredentials: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    nativeSdks: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.String)).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = (description: string, help?: string) => ({ description, ...(help !== undefined && { help: { command: help, example: {} } }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, combineGlobPatterns(Array.dedupe(HOSTS.map(({ manifest }) => `**/${manifest}`))), function* (files, { workspaceRoot, options: settings, exec, isProject, relativize, input, link, forEach }) {
    const [fs, { storeCredentials, nativeSdks: sdks }] = yield* Effect.all([FileSystem.FileSystem, Schema.decodeUnknownEffect(Options)(settings)]);
    const workspaces = (yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, ['**/package.json']))).filter((file) => isProject(posix.dirname(file)));
    const patterns = HOSTS.flatMap(({ lock }) => (lock === undefined ? [] : [`**/${lock}`]));
    const locks = new Map((yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, patterns))).map((file) => [posix.dirname(file), file] as const));
    const members = yield* forEach(workspaces, (file) => Effect.sync(() => readJsonFile<Partial<PackageJson>>(join(workspaceRoot, file))));
    const manifests = yield* forEach(files, (file) => Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), (text) => route(text, file)));
    const requirements = members.map(([file, { name = posix.dirname(file), dependencies, devDependencies, optionalDependencies, peerDependencies }]) => ({ root: posix.dirname(file), name, names: Record.keys({ ...dependencies, ...devDependencies, ...optionalDependencies, ...peerDependencies }) }));
    const items = manifests.flatMap(([file, found]) => Option.toArray(found).map((fields) => ({ ...fields, file, root: posix.join(file, posix.relative(fields.host.manifest, '.')) })));
    const uses = Array.cartesianWith(
        items.filter(({ packages }) => packages !== undefined),
        items,
        (plugin, user) => ({
            plugin,
            user,
            contained: user.folders?.some((folder) => isContainedRelativePath(posix.relative(posix.join(user.root, folder), plugin.root))) === true && user.references?.some(({ name, enabled }) => !enabled && name === plugin.name) !== true,
            referenced: plugin !== user && user.references?.some(({ name, enabled }) => enabled && name === plugin.name) === true,
        }),
    ).filter(({ contained, referenced }) => contained || referenced);
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: items.map((data, index) => ({ index, data })), edges: uses.map(({ plugin, user }, index) => ({ index, source: items.indexOf(plugin), target: items.indexOf(user), data: undefined })) });
    const engine = quoteShellArg(relativize(fileURLToPath(import.meta.resolve('#/engine'))));
    const edges = items.flatMap(({ root, packages = {} }) => Record.values(packages).map(({ project }): RawProjectGraphDependency => ({ source: root, target: project, type: DependencyType.implicit })));
    yield* link(() => edges);
    return items.map((item, index): CreateNodesResultArray[number] => {
        const { file, root, name, version, folders, packages, host } = item;
        const { technology, archive, build, pack } = host;
        const [manifest, source, builder, variants, session] = [posix.relative(root, file), input(root), `build--${technology}`, Struct.pick(host, ['configurations']), Struct.pick(host, ['parallelism'])];
        const packer = packages === undefined ? builder : `pack--${technology}`;
        const dependencies = uses.filter(({ user }) => user === item);
        const loaders = graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable).filter((other) => other.folders !== undefined);
        const hosts = folders === undefined ? uses.filter(({ plugin, contained }) => plugin === item && contained).map(({ user }) => user) : [item];
        const users = loaders.filter((other) => !hosts.includes(other));
        const installs = dependencies.filter(({ contained }) => !contained).map(({ plugin }) => plugin.name);
        const builds = hosts.length > 0 ? [{ projects: hosts.map((other) => other.name), target: 'build' }] : [];
        const packageName = requirements.find((member) => member.root === root)?.name;
        const dependents = requirements.filter((member) => packageName !== undefined && member.names.includes(packageName)).map(Struct.get('name'));
        const released = { dependsOn: [packer, ...(dependents.length > 0 ? [{ projects: dependents, target: 'pack--*' }] : [])], inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }] };
        const { [technology]: nativeSdks = {} } = sdks;
        const { outputPath = build === undefined ? '{projectRoot}/Saved' : '{projectRoot}' } = settings;
        const inputs: NonNullable<TargetConfiguration['inputs']> = [
            source,
            `^${source}`,
            ...(pack === undefined ? [] : [{ dependentTasksOutputFiles: '**/*' }]),
            ...(packages === undefined ? [] : ['platform', posix.join('{workspaceRoot}', root, '**/*')]),
            ...Array.fromNullishOr(UndefinedOr.map(host.lock, (lock) => findProjectForPath(posix.join(root, lock), locks))).map((at) => `{workspaceRoot}/${at}`),
            ...Array.fromNullishOr(host.runtime).map((runtime) => ({ runtime })),
            ...Record.collect(nativeSdks, (variable, header) => ({ runtime: `node --print ${quoteShellArg("process.env[process.argv[1]] && fs.readFileSync(path.join(process.env[process.argv[1]], process.argv[2]), 'utf-8')")} ${variable} ${quoteShellArg(header)}` })),
            ...loaders.map((other) => ({ runtime: `node ${engine} ${quoteShellArg(other.file)}` })),
        ];
        const cached = { cache: true, inputs, ...(installs.length > 0 && { dependsOn: [{ projects: installs, target: 'install' }] }) };
        const editor = { descriptor: file, hosts: loaders.map((other) => other.file) };
        const packaging = { ...editor, dependencies: dependencies.filter(({ referenced }) => referenced).map((use) => use.plugin.file) };
        const operations: Readonly<Record<string, (TargetConfiguration & { readonly command: string; readonly help?: string }) | undefined>> = {
            build: UndefinedOr.map(build, ({ options, ...operation }) => ({
                ...cached,
                ...operation,
                ...(pack !== undefined && { dependsOn: ['build--*'] }),
                outputs: [`{options.outputPath}/*${archive}`],
                ...variants,
                options: { outputPath, ...options?.(file), ...(Record.keys(nativeSdks).length > 0 && { nativeSdks }) },
            })),
            check: UndefinedOr.map(host.check, ({ argv, ...operation }) => ({ ...cached, executor: 'nx:run-commands', ...operation, options: { command: [...argv, root] } })),
            ...(folders !== undefined && {
                build: { ...cached, command: 'UnrealBuildTool', outputs: ['Binaries', ...folders.map((folder) => posix.join(folder, '**', 'Binaries'))].map((output) => posix.join('{workspaceRoot}', root, output)), options: { ...editor, arguments: ['Development'] } },
                typegen: { command: 'UnrealBuildTool -Mode=GenerateClangDatabase', inputs: ['default', '^default'], options: { ...editor, arguments: ['DebugGame', '-Mode=GenerateClangDatabase'], databases: folders } },
                check: { ...cached, command: 'UnrealBuildTool -StaticAnalyzer=Default', options: { ...editor, arguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] } },
            }),
            ...(packages !== undefined && {
                build: { ...cached, command: 'AutomationTool BuildPlugin -StrictIncludes', outputs: ['{options.package}', ...Record.keys(packages).map((folder) => posix.join('{workspaceRoot}', root, folder, '*'))], options: { ...packaging, package: posix.join(outputPath, 'package') } },
                test: {
                    ...cached,
                    command: 'UnrealEditor-Cmd Automation RunTests in each project loading it',
                    inputs: [...inputs, ...loaders.map((other) => ({ input: input(other.root), projects: other.name }))],
                    dependsOn: [`install--${technology}`],
                    outputs: ['{options.report}'],
                    options: { ...editor, arguments: ['Development'], report: posix.join(outputPath, 'report') },
                },
                pack: {
                    ...cached,
                    command: 'Fab store checks, then a zip per engine of tracked sources, installed packages, and EngineVersion',
                    dependsOn: [builder],
                    outputs: ['{options.archive}'],
                    options: { ...packaging, builds: posix.join(outputPath, 'package'), archive: posix.join(outputPath, 'archive') },
                },
            }),
            ...(users.length > 0 && {
                install: {
                    command: 'a copy of its package into the Plugins folder of each project enabling it from elsewhere',
                    dependsOn: [builder, ...builds],
                    inputs: ['default', '^default'],
                    options: { descriptor: file, users: users.map((other) => other.file), builds: posix.join(outputPath, 'package') },
                },
            }),
        };
        const targets = {
            ...(build === undefined && {
                [`check--${technology}`]: { executor: 'nx:noop', dependsOn: [builder], inputs, metadata: describe(`Checks through the ${builder} compile`) },
                [`install--${technology}`]: { executor: 'nx:noop', dependsOn: builds, inputs: ['default', '^default'], metadata: describe(`Builds ${builds.flatMap(Struct.get('projects')).join(', ')}, where it loads`) },
            }),
            ...Record.mapEntries(Record.filter(operations, Predicate.isNotUndefined), ({ command, help, ...target }, verb) => [
                `${verb}--${technology}`,
                { ...(build === undefined && { executor: 'unreal-build', parallelism: false }), ...target, metadata: describe(`Runs ${verb} of ${manifest} through ${command}`, help) },
            ]),
            ...UndefinedOr.map(host.install, ({ command, help, unpacked }) => ({
                [`install--${technology}`]: { dependsOn: [unpacked === true ? `build--!(${technology})` : builder], ...variants, ...session, metadata: describe(`Installs the build through ${command}`, help) },
            })),
            ...UndefinedOr.map(host.serve, (command) => ({
                [`serve--${technology}`]: { continuous: true, dependsOn: [`build--!(${technology})`], metadata: describe(`Serves the build to running hosts through ${command}`) },
            })),
            ...UndefinedOr.map(archive, () => ({ 'attach--gh': released })),
            ...UndefinedOr.map(host.deploy, ({ command }) => ({
                [`deploy--${technology}`]: { ...released, ...session, metadata: describe(`Sets the store item of the ${archive} package through ${command}`) },
                [`dry-run--${technology}`]: { executor: 'deploy', ...session, options: { dryRun: true, outputsOf: `deploy--${technology}` }, metadata: describe(`Prints each change deploy--${technology} makes over the packages and images on disk, running no task`) },
            })),
            ...UndefinedOr.map(host.publish, ({ store, command, credential }) => ({
                'nx-release-publish': {
                    dependsOn: [packer],
                    options: { credential: storeCredentials[technology] ?? credential },
                    metadata: { description: `Publishes the ${archive} packages of the project to ${store} with ${command}, under the credential its credential option names`, help: { command: `${exec} nx run --help`, example: { options: { dryRun: true } } } },
                },
            })),
        };
        const project = {
            name,
            metadata: { technologies: [technology] },
            tags: build === undefined ? [...Object.keys(UNREAL).map((os) => `os:${os}`), `host:${technology}`] : [],
            ...(dependencies.length > 0 && { implicitDependencies: dependencies.map((use) => use.plugin.name) }),
            ...(host.write !== undefined && version !== undefined && { release: { version: { versionActionsOptions: { manifest } } } }),
            targets: build === undefined && loaders.length === 0 ? {} : targets,
        };
        return [file, { projects: { [root]: project } }];
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
