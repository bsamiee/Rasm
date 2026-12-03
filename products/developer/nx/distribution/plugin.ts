import { join, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { type CreateNodesResultArray, DependencyType, normalizePath, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { combineGlobPatterns, findProjectForPath } from '@nx/devkit/internal';
import { globbed, inside } from '@rasm/nx/files';
import { infer } from '@rasm/nx/inference';
import { Folder, line } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Function, Option, Record, Schema, Struct } from 'effect';
import { Association, UNREAL } from '#/engine';
import { HOSTS, type Host, route } from '#/host-packages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UPSTREAM = { dependentTasksOutputFiles: '**/*' } as const;
const UNSTATED = ['default', '^default'];

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.String),
        storeCredentials: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        nativeSdks: Schema.optionalKey(Schema.Record(Schema.String, Folder.pipe(Schema.toEncoded, Schema.Array))),
    }),
) {}

const Requirements = Schema.optionalKey(Schema.Record(Schema.String, Schema.String));
const Member = Schema.fromJsonString(Schema.Struct({ name: Schema.String, dependencies: Requirements, devDependencies: Requirements, optionalDependencies: Requirements, peerDependencies: Requirements }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (files: readonly string[], { workspaceRoot, holds, input, forEach }: Parameters<Parameters<typeof infer>[3]>[2]) {
    const fs = yield* FileSystem.FileSystem;
    const [packages, locked] = yield* Effect.all([
        globbed(workspaceRoot, ['**/package.json']),
        globbed(
            workspaceRoot,
            HOSTS.flatMap(({ lock }) => (lock === undefined ? [] : [`**/${lock}`])),
        ),
    ]);
    const members = yield* forEach(
        packages.filter((file) => holds(posix.dirname(file))),
        (file) => Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), Schema.decodeEffect(Member)),
    );
    const manifests = yield* forEach(files, (file) => Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), (text) => route(file, text)));
    const names = new Map(members.map(([file, { name }]) => [posix.dirname(file), name] as const));
    const requirements = members.flatMap(([, { name, ...required }]) =>
        Object.values(required)
            .flatMap(Struct.keys)
            .map((dependency) => ({ dependency, name })),
    );
    const locks = new Map(locked.map((file) => [posix.dirname(file), file] as const));
    return manifests
        .flatMap(([, found]) => Option.toArray(found))
        .map(({ file, host, fields }) => {
            const root = posix.join(file, posix.relative(host.manifest, '.'));
            return {
                file,
                root,
                host,
                fields,
                named: input(root),
                dependents: Array.dedupe(requirements.filter(({ dependency }) => dependency === names.get(root)).map(Struct.get('name'))),
                lock: host.lock === undefined ? [] : Array.fromNullishOr(findProjectForPath(posix.join(root, host.lock), locks)),
            };
        });
});

const inferProjects = (declared: Effect.Success<ReturnType<typeof read>>, settings: Options, workspaceRoot: string) => {
    const identified = ['node', normalizePath(relative(workspaceRoot, fileURLToPath(import.meta.resolve('#/engine'))))];
    const hosts = Function.memoize((item: (typeof declared)[number]) =>
        item.fields.folders === undefined ? declared.filter((other) => (other.fields.folders ?? []).some((folder) => inside(posix.join(other.root, folder))(item.root)) && !(other.fields.references ?? []).some((reference) => reference.name === item.fields.name && !reference.enabled)) : [item],
    );
    const uses = Function.memoize((item: (typeof declared)[number]) => declared.filter((other) => other !== item && (item.fields.references ?? []).some((reference) => reference.enabled && reference.name === other.fields.name)));
    const reach = (item: (typeof declared)[number], reached: readonly (typeof declared)[number][]): readonly (typeof declared)[number][] =>
        Array.dedupe(declared.filter((other) => !reached.includes(other) && uses(other).includes(item)).flatMap((other) => (other.fields.folders === undefined ? [...hosts(other), ...reach(other, [...reached, other])] : [other]))).filter((other) => !hosts(item).includes(other));
    return declared.map((item): CreateNodesResultArray[number] => {
        const { file, root, fields, named } = item;
        const users = reach(item, [item]);
        const loading = [...hosts(item), ...users];
        const hosting = loading.filter((other) => other !== item);
        const offered: Host = fields.folders === undefined && item.host.standalone === true && hosting.length === 0 ? Struct.omit(item.host, ['archive', 'operations', 'publish']) : item.host;
        const { technology, archive, standalone = false, configurations = [], operations = {}, pack, runtime = [], install, publish, write, output, outputs, serve } = offered;
        const forwarded = configurations.length > 0 ? { configurations: Record.fromIterableWith(configurations, (name) => [name, {}] as const) } : {};
        const manifest = posix.relative(root, file);
        const linked = Array.dedupe([...declared.filter((other) => other !== item && hosts(other).includes(item)), ...uses(item)].map((other) => other.fields.name));
        const outputPath = settings.outputPath ?? posix.join('{projectRoot}', output);
        const sdks = Record.getSomes({ nativeSdks: Option.fromUndefinedOr(settings.nativeSdks?.[technology]) });
        const stated = { ...fields, root, descriptor: file, outputPath, hosts: loading.map((other) => other.file), dependencies: uses(item).map((other) => other.file), users: users.map((other) => other.file) };
        const inputs: NonNullable<TargetConfiguration['inputs']> = [
            named,
            `^${named}`,
            ...(pack === undefined ? [] : [UPSTREAM]),
            ...item.lock.map((at) => `{workspaceRoot}/${at}`),
            ...runtime.map((command) => ({ runtime: command })),
            ...loading.filter((other) => other.fields.folders !== undefined).map((other) => ({ runtime: line([...identified, other.file]) })),
        ];
        const engined: NonNullable<TargetConfiguration['inputs']> = [...inputs, ...hosting.map((other) => (other.fields.folders === undefined ? `{workspaceRoot}/${other.file}` : { json: `{workspaceRoot}/${other.file}`, fields: Struct.keys(Association.fields) }))];
        const loaded: NonNullable<TargetConfiguration['inputs']> = [...inputs, ...hosting.map((other) => ({ input: other.named, projects: other.fields.name }))];
        const needed = uses(item).filter((other) => !hosts(other).includes(item));
        const required = needed.length > 0 ? [{ projects: needed.map((other) => other.fields.name), target: 'install' }] : [];
        const builder = operations.build === undefined ? 'build' : `build--${technology}`;
        const packer = operations.pack === undefined ? builder : `pack--${technology}`;
        const held = hosts(item).length > 0 ? [{ projects: hosts(item).map((other) => other.fields.name), target: 'build' }] : [];
        const operated = (verb: keyof typeof operations, extra: TargetConfiguration) =>
            Option.map(Option.fromUndefinedOr(operations[verb]), ({ executor = 'nx:run-commands', command, help, options = () => ({ outputPath, ...sdks }) }): TargetConfiguration => ({
                executor,
                ...(standalone && { parallelism: false }),
                ...extra,
                options: options(stated),
                metadata: { description: `Runs the ${verb} of the ${technology} project its ${manifest} declares through ${command}`, ...(help !== undefined && { help: { command: help, example: {} } }) },
            }));
        const written = [
            ...(operations.pack === undefined ? [...Array.fromNullishOr(archive).map((extension) => `{options.outputPath}/*${extension}`), ...(outputs?.(fields) ?? []).map((at) => posix.join('{projectRoot}', at))] : ['{options.package}']),
            ...Record.keys(fields.packages ?? {}).map((folder) => posix.join('{projectRoot}', folder, '*')),
        ];
        const dependsOn = [...(pack === undefined ? [] : ['build--*']), ...required];
        const checked = Option.map(
            Option.filter(Option.fromUndefinedOr(operations.build), () => standalone),
            (): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [builder], inputs: engined, metadata: { description: `Checks the ${technology} project with its ${builder} compile` } }),
        );
        const installed = Option.firstSomeOf([
            Option.map(Option.fromUndefinedOr(install), ({ command, help, unpacked = false }): TargetConfiguration => ({
                dependsOn: [unpacked ? `build--!(${technology})` : builder],
                ...forwarded,
                metadata: { description: `Installs what build wrote in the run's configuration where its host loads it with ${command}`, ...(help !== undefined && { help: { command: help, example: {} } }) },
            })),
            Option.filter(operated('install', { dependsOn: [builder, ...held], inputs: UNSTATED }), () => users.length > 0),
            Option.map(Array.head(held), (host): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [host], inputs: UNSTATED, metadata: { description: `Builds ${host.projects.join(', ')}, the host the result loads in, with its build target` } })),
        ]);
        return [
            file,
            {
                projects: {
                    [root]: {
                        name: fields.name,
                        metadata: { technologies: [technology] },
                        tags: standalone ? [...Object.keys(UNREAL).map((os) => `os:${os}`), `host:${technology}`] : [],
                        ...(standalone && linked.length > 0 && { implicitDependencies: linked }),
                        ...(write !== undefined && fields.version !== undefined && { release: { version: { versionActionsOptions: { manifest } } } }),
                        targets: Record.getSomes({
                            [`build--${technology}`]: operated('build', { ...(dependsOn.length > 0 && { dependsOn }), ...(written.length > 0 && { cache: true }), inputs: engined, outputs: written, ...forwarded }),
                            [`typegen--${technology}`]: operated('typegen', { inputs: UNSTATED }),
                            [`check--${technology}`]: Option.orElse(operated('check', { cache: true, inputs: engined, ...(required.length > 0 && { dependsOn: required }), outputs: [] }), () => checked),
                            [`test--${technology}`]: Option.filter(operated('test', { cache: true, inputs: loaded, dependsOn: [`install--${technology}`], outputs: ['{options.report}'] }), () => hosting.length > 0),
                            [`pack--${technology}`]: operated('pack', { cache: true, inputs: engined, dependsOn: [builder], outputs: ['{options.archive}'] }),
                            [`install--${technology}`]: installed,
                            [`serve--${technology}`]: Option.map(Option.fromUndefinedOr(serve), (command): TargetConfiguration => ({
                                continuous: true,
                                dependsOn: [`build--!(${technology})`],
                                metadata: { description: `Serves what build wrote to the running hosts that load it with ${command}, until the run ends` },
                            })),
                            'attach--gh': Option.map(Option.fromUndefinedOr(archive), (): TargetConfiguration => ({
                                dependsOn: [packer, ...(item.dependents.length > 0 ? [{ projects: item.dependents, target: 'pack--*' }] : [])],
                                inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }],
                            })),
                            'nx-release-publish': Option.map(Option.fromUndefinedOr(publish), ({ store, command, credential }): TargetConfiguration => ({
                                dependsOn: [packer, '^nx-release-publish'],
                                options: { credential: settings.storeCredentials?.[technology] ?? credential, ...sdks },
                                metadata: { description: `Publishes the ${archive} packages of the project to ${store} with ${command}, under the credential its credential option names` },
                            })),
                        }),
                    },
                },
            },
        ];
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, combineGlobPatterns(Array.dedupe(HOSTS.map(({ manifest }) => `**/${manifest}`))), Options, function* (files, settings, workspace) {
    const declared = yield* read(files, workspace);
    const edges = declared.flatMap(({ root, fields }) => Record.values(fields.packages ?? {}).map(({ project }): RawProjectGraphDependency => ({ source: root, target: project, type: DependencyType.implicit })));
    yield* workspace.link(() => edges);
    return inferProjects(declared, settings, workspace.workspaceRoot);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
