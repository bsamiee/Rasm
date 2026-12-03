import { join, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { type CreateNodesResultArray, DependencyType, normalizePath, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { combineGlobPatterns, findProjectForPath } from '@nx/devkit/internal';
import { globbed, inside } from '@rasm/nx/files';
import { infer } from '@rasm/nx/inference';
import { Folder, line } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Graph, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Association, UNREAL } from '#/engine';
import { HOSTS, route } from '#/host-packages';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.String),
    storeCredentials: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
    nativeSdks: Schema.optionalKey(Schema.Record(Schema.String, Folder.pipe(Schema.toEncoded, Schema.Array))),
});
const Requirements = Schema.optionalKey(Schema.Record(Schema.String, Schema.String));
const Member = Schema.fromJsonString(Schema.Struct({ name: Schema.String, dependencies: Requirements, devDependencies: Requirements, optionalDependencies: Requirements, peerDependencies: Requirements }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, combineGlobPatterns(Array.dedupe(HOSTS.map(({ manifest }) => `**/${manifest}`))), Options, function* (files, settings, { workspaceRoot, exec, platform, holds, input, link, forEach }) {
    const fs = yield* FileSystem.FileSystem;
    const workspaces = (yield* globbed(workspaceRoot, ['**/package.json'])).filter((file) => holds(posix.dirname(file)));
    const patterns = HOSTS.flatMap(({ lock }) => (lock === undefined ? [] : [`**/${lock}`]));
    const locked = yield* globbed(workspaceRoot, patterns);
    const members = yield* forEach(workspaces, (file) => Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), Schema.decodeEffect(Member)));
    const manifests = yield* forEach(files, (file) => Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), (text) => route(text, file)));
    const locks = new Map(locked.map((file) => [posix.dirname(file), file] as const));
    const requirements = members.map(([file, { name, ...required }]) => ({ root: posix.dirname(file), name, required: Object.values(required).flatMap(Struct.keys) }));
    const items = manifests.flatMap(([file, found]) => Option.toArray(found).map((fields) => ({ ...fields, file, root: posix.join(file, posix.relative(fields.host.manifest, '.')) })));
    const plugins = items.filter(({ host, folders }) => host.standalone === true && folders === undefined);
    const pairs = Array.cartesian(plugins, items);
    const contents = pairs.filter(([plugin, { root, folders = [], references = [] }]) => folders.some((folder) => inside(posix.join(root, folder))(plugin.root)) && !references.some(({ name, enabled }) => !enabled && name === plugin.name));
    const references = pairs.filter(([plugin, user]) => plugin !== user && user.references?.some(({ name, enabled }) => enabled && name === plugin.name) === true);
    const loading = [...contents, ...references].map(([plugin, user], index) => ({ index, source: items.indexOf(plugin), target: items.indexOf(user), data: undefined }));
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: items.map((data, index) => ({ index, data })), edges: loading });
    const argv = ['node', normalizePath(relative(workspaceRoot, fileURLToPath(import.meta.resolve('#/engine'))))];
    const edges = items.flatMap(({ root, packages = {} }) => Record.values(packages).map(({ project }): RawProjectGraphDependency => ({ source: root, target: project, type: DependencyType.implicit })));
    yield* link(() => edges);
    return items.map((item, index): CreateNodesResultArray[number] => {
        const { file, root, name, version, folders, host } = item;
        const { technology, archive, standalone = false, operations, install, serve, publish } = host;
        const manifest = posix.relative(root, file);
        const builder = `build--${technology}`;
        const source = input(root);
        const packer = operations.pack === undefined ? builder : `pack--${technology}`;
        const hosts = folders === undefined ? contents.filter(([plugin]) => plugin === item).map(([, project]) => project) : [item];
        const loaders = graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable).filter((other) => other.folders !== undefined);
        const users = loaders.filter((other) => !hosts.includes(other));
        const others = loaders.filter((other) => other !== item);
        const contained = contents.filter(([, project]) => project === item).map(([plugin]) => plugin);
        const dependencies = references.filter(([, user]) => user === item).map(([plugin]) => plugin);
        const linked = Array.dedupe([...contained, ...dependencies].map((other) => other.name));
        const needed = dependencies.filter((other) => !contained.includes(other)).map((other) => other.name);
        const packaged = requirements.find((member) => member.root === root);
        const dependents = requirements.filter(({ required }) => packaged !== undefined && required.includes(packaged.name)).map(Struct.get('name'));
        const outputPath = settings.outputPath ?? (standalone ? '{projectRoot}/Saved' : '{projectRoot}');
        const sdks = Record.getSomes({ nativeSdks: Option.fromUndefinedOr(settings.nativeSdks?.[technology]) });
        const subject = { ...item, descriptor: file, outputPath, hosts: loaders.map((other) => other.file), dependencies: dependencies.map((other) => other.file), users: users.map((other) => other.file) };
        const inputs: NonNullable<TargetConfiguration['inputs']> = [
            source,
            `^${source}`,
            ...(host.pack === undefined ? [] : [{ dependentTasksOutputFiles: '**/*' }]),
            ...Array.fromNullishOr(UndefinedOr.map(host.lock, (lock) => findProjectForPath(posix.join(root, lock), locks))).map((at) => `{workspaceRoot}/${at}`),
            ...Array.fromNullishOr(host.runtime).map((runtime) => ({ runtime })),
            ...(operations.pack === undefined ? [] : [platform]),
            ...loaders.map((other) => ({ runtime: line([...argv, other.file]) })),
        ];
        const engined = [...inputs, ...others.map((other) => ({ json: `{workspaceRoot}/${other.file}`, fields: Struct.keys(Association.fields) }))];
        const installs = needed.length > 0 ? [{ projects: needed, target: 'install' }] : [];
        const builds = hosts.length > 0 ? [{ projects: hosts.map((other) => other.name), target: 'build' }] : [];
        const dependsOn = [...(host.pack === undefined ? [] : ['build--*']), ...installs];
        const libraries = Record.keys(item.packages ?? {}).map((folder) => posix.join(folder, '*'));
        const packed = operations.pack === undefined ? Array.fromNullishOr(archive).map((extension) => `{options.outputPath}/*${extension}`) : ['{options.package}'];
        const outputs = [...packed, ...[...(host.outputs?.(item) ?? []), ...libraries].map((at) => posix.join('{workspaceRoot}', root, at))];
        const operate = (verb: keyof typeof operations, extra: TargetConfiguration) =>
            Option.map(Option.fromUndefinedOr(operations[verb]), ({ executor = 'nx:run-commands', command, help, options = () => ({ outputPath, ...sdks }) }): TargetConfiguration => ({
                executor,
                ...(standalone && { parallelism: false }),
                ...extra,
                options: options(subject),
                metadata: { description: `Runs the ${verb} of the ${technology} project its ${manifest} declares through ${command}`, ...(help !== undefined && { help: { command: help, example: {} } }) },
            }));
        const targets = Record.getSomes({
            [builder]: operate('build', { ...(dependsOn.length > 0 && { dependsOn }), ...(outputs.length > 0 && { cache: true }), inputs: engined, outputs, ...Struct.pick(host, ['configurations']) }),
            [`typegen--${technology}`]: operate('typegen', { inputs: ['default', '^default'] }),
            [`check--${technology}`]: Option.firstSomeOf([
                operate('check', { cache: true, inputs: engined, ...(installs.length > 0 && { dependsOn: installs }), outputs: [] }),
                Option.liftPredicate({ executor: 'nx:noop', dependsOn: [builder], inputs: engined, metadata: { description: `Checks the ${technology} project with its ${builder} compile` } }, () => standalone),
            ]),
            [`test--${technology}`]: operate('test', { cache: true, inputs: [...inputs, ...others.map((other) => ({ input: input(other.root), projects: other.name }))], dependsOn: [`install--${technology}`], outputs: ['{options.report}'] }),
            [`pack--${technology}`]: operate('pack', { cache: true, inputs: engined, dependsOn: [builder], outputs: ['{options.archive}'] }),
            [`install--${technology}`]: Option.firstSomeOf([
                Option.map(Option.fromUndefinedOr(install), ({ command, help, unpacked = false }): TargetConfiguration => ({
                    dependsOn: [unpacked ? `build--!(${technology})` : builder],
                    ...Struct.pick(host, ['configurations']),
                    metadata: { description: `Installs what build wrote in the run's configuration where its host loads it with ${command}`, ...(help !== undefined && { help: { command: help, example: {} } }) },
                })),
                Option.filter(operate('install', { dependsOn: [builder, ...builds], inputs: ['default', '^default'] }), () => users.length > 0),
                Option.map(Array.head(builds), (build): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [build], inputs: ['default', '^default'], metadata: { description: `Builds ${build.projects.join(', ')}, the host the result loads in, with its build target` } })),
            ]),
            [`serve--${technology}`]: Option.map(Option.fromUndefinedOr(serve), (command): TargetConfiguration => ({
                continuous: true,
                dependsOn: [`build--!(${technology})`],
                metadata: { description: `Serves what build wrote to the running hosts that load it with ${command}, until the run ends` },
            })),
            'attach--gh': Option.map(Option.fromUndefinedOr(archive), (): TargetConfiguration => ({ dependsOn: [packer, ...(dependents.length > 0 ? [{ projects: dependents, target: 'pack--*' }] : [])], inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }] })),
            'nx-release-publish': Option.map(Option.fromUndefinedOr(publish), ({ store, command, credential }): TargetConfiguration => ({
                dependsOn: [packer, '^nx-release-publish'],
                options: { credential: settings.storeCredentials?.[technology] ?? credential, ...sdks },
                metadata: { description: `Publishes the ${archive} packages of the project to ${store} with ${command}, under the credential its credential option names`, help: { command: `${exec} nx run --help`, example: { options: { dryRun: true } } } },
            })),
        });
        const project = {
            name,
            metadata: { technologies: [technology] },
            tags: standalone ? [...Object.keys(UNREAL).map((os) => `os:${os}`), `host:${technology}`] : [],
            ...(linked.length > 0 && { implicitDependencies: linked }),
            ...(host.write !== undefined && version !== undefined && { release: { version: { versionActionsOptions: { manifest } } } }),
            targets: standalone && loaders.length === 0 ? {} : targets,
        };
        return [file, { projects: { [root]: project } }];
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
