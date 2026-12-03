import { join, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext, DependencyType, normalizePath, type ProjectConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { combineGlobPatterns, findProjectForPath } from '@nx/devkit/internal';
import { globbed, inside } from '@rasm/nx/files';
import { aggregated, type Anchor, anchored, executors, inferring, linking, namedInput, tagged, templated, type Verbs } from '@rasm/nx/inference';
import { Folder, line, run } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Function, Option, Record, Schema, Struct } from 'effect';
import { Association, UNREAL } from '#/engine';
import collection from '#/executors.json' with { type: 'json' };
import { HOSTS, type Host, route } from '#/host-packages';
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXECUTORS = executors(plugin.name, collection.executors);
const FILES = combineGlobPatterns(Array.dedupe(HOSTS.map(({ manifest }) => `**/${manifest}`)));
const UPSTREAM = { dependentTasksOutputFiles: '**/*' } as const;
const RECEIVED: NonNullable<TargetConfiguration['inputs']> = [UPSTREAM, { externalDependencies: [] }];
const UNSTATED: NonNullable<TargetConfiguration['inputs']> = ['default', '^default', { externalDependencies: [] }];

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.String),
        storeCredentials: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        nativeSdks: Schema.optionalKey(Schema.Record(Schema.String, Folder.pipe(Schema.toEncoded, Schema.Array))),
    }),
) {}

const Requirements = Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Member = Schema.fromJsonString(Schema.Struct({ name: Schema.String, dependencies: Requirements, devDependencies: Requirements, optionalDependencies: Requirements, peerDependencies: Requirements }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (manifests: readonly string[], anchor: Anchor, context: CreateNodesContext) {
    const fs = yield* FileSystem.FileSystem;
    const { workspaceRoot } = context;
    const packages = yield* globbed(workspaceRoot, ['**/package.json']);
    const [members, undecoded] = yield* Effect.partition(
        packages.filter((file) => anchor.holds(posix.dirname(file))),
        (file) =>
            fs
                .readFileString(join(workspaceRoot, file))
                .pipe(Effect.flatMap(Schema.decodeEffect(Member)), Effect.mapBoth({ onFailure: (error): [string, Error] => [file, error], onSuccess: ({ name, ...required }) => ({ root: posix.dirname(file), name, required: Object.values(required).flatMap((held) => Object.keys(held)) }) })),
        { concurrency: 'unbounded' },
    );
    const requiring = Array.groupBy(
        members.flatMap(({ name, required }) => required.map((dependency) => ({ dependency, name }))),
        Struct.get('dependency'),
    );
    const dependents = Record.fromIterableWith(members, ({ root, name }) => [root, (requiring[name] ?? []).map(Struct.get('name'))]);
    const [held, unread] = yield* Effect.partition(
        manifests,
        (file) =>
            fs.readFileString(join(workspaceRoot, file)).pipe(
                Effect.flatMap((text) => route(file, text)),
                Effect.mapError((error): [string, Error] => [file, error]),
            ),
        { concurrency: 'unbounded' },
    );
    const locks = new Map(
        (yield* globbed(
            workspaceRoot,
            HOSTS.flatMap(({ lock }) => (lock === undefined ? [] : [`**/${lock}`])),
        )).map((file) => [posix.dirname(file), file]),
    );
    const declared = Array.getSomes(held).map(({ file, host, fields }) => {
        const root = posix.join(file, posix.relative(host.manifest, '.'));
        return { file, root, named: namedInput(root, context), fields, host, dependents: dependents[root] ?? [], lock: host.lock === undefined ? [] : Array.fromNullishOr(findProjectForPath(posix.join(root, host.lock), locks)) };
    });
    return { declared, failures: [...undecoded, ...unread] };
});

const projects = (declared: Effect.Success<ReturnType<typeof read>>['declared'], settings: Options, context: CreateNodesContext, anchor: Anchor) => {
    const identified = ['node', normalizePath(relative(anchor.workspaceRoot, fileURLToPath(import.meta.resolve('#/engine'))))];
    const hosts = Function.memoize((item: (typeof declared)[number]) =>
        item.fields.folders === undefined ? declared.filter((other) => (other.fields.folders ?? []).some((folder) => inside(posix.join(other.root, folder))(item.root)) && !(other.fields.references ?? []).some((reference) => reference.name === item.fields.name && !reference.enabled)) : [item],
    );
    const uses = Function.memoize((item: (typeof declared)[number]) => declared.filter((other) => other !== item && (item.fields.references ?? []).some((reference) => reference.enabled && reference.name === other.fields.name)));
    const reach = (item: (typeof declared)[number], reached: readonly (typeof declared)[number][]): readonly (typeof declared)[number][] =>
        Array.dedupe(declared.filter((other) => !reached.includes(other) && uses(other).includes(item)).flatMap((other) => (other.fields.folders === undefined ? [...hosts(other), ...reach(other, [...reached, other])] : [other]))).filter((other) => !hosts(item).includes(other));
    const [ran, release] = [`${anchor.exec} nx run --help`, tagged(context.nxJsonConfiguration)];
    return declared.map((item) => {
        const users = reach(item, [item]);
        const loading = [...hosts(item), ...users];
        const hosting = loading.filter((other) => other !== item);
        const offered: Host = item.fields.folders === undefined && item.host.standalone === true && hosting.length === 0 ? Struct.omit(item.host, ['archive', 'operations', 'publish']) : item.host;
        const { technology, archive, standalone = false, configurations = [], operations = {}, pack, runtime = [], install, publish, write, output } = offered;
        const forwarded = configurations.length > 0 ? { configurations: Record.fromIterableWith(configurations, (name) => [name, {}] as const) } : {};
        const manifest = posix.relative(item.root, item.file);
        const linked = Array.dedupe([...declared.filter((other) => other !== item && hosts(other).includes(item)), ...uses(item)].map((other) => other.fields.name));
        const outputPath = settings.outputPath ?? posix.join('{projectRoot}', output);
        const sdks = Record.getSomes({ nativeSdks: Option.fromUndefinedOr(settings.nativeSdks?.[technology]) });
        const stated = { ...item.fields, root: item.root, descriptor: item.file, outputPath, hosts: loading.map(({ file }) => file), dependencies: uses(item).map(({ file }) => file), users: users.map(({ file }) => file) };
        const inputs: NonNullable<TargetConfiguration['inputs']> = [
            item.named,
            `^${item.named}`,
            ...(pack === undefined ? [] : [UPSTREAM]),
            ...item.lock.map((file) => `{workspaceRoot}/${file}`),
            ...runtime.map((command) => ({ runtime: command })),
            ...loading.filter((other) => other.fields.folders !== undefined).map((other) => ({ runtime: line([...identified, other.file]) })),
            { externalDependencies: [] },
        ];
        const engined: NonNullable<TargetConfiguration['inputs']> = [...inputs, ...hosting.map(({ file, fields }) => (fields.folders === undefined ? `{workspaceRoot}/${file}` : { json: `{workspaceRoot}/${file}`, fields: Struct.keys(Association.fields) }))];
        const loaded: NonNullable<TargetConfiguration['inputs']> = [...inputs, ...hosting.map((other) => ({ input: other.named, projects: other.fields.name }))];
        const needed = uses(item).filter((other) => !hosts(other).includes(item));
        const required = needed.length > 0 ? [{ projects: needed.map((other) => other.fields.name), target: 'install' }] : [];
        const builder = operations.build === undefined ? 'build' : `build--${technology}`;
        const packer = operations.pack === undefined ? builder : `pack--${technology}`;
        const held = hosts(item).length > 0 ? [{ projects: hosts(item).map((other) => other.fields.name), target: 'build' }] : [];
        const operated = (verb: keyof typeof operations, extra: TargetConfiguration) =>
            Option.map(Option.fromUndefinedOr(operations[verb]), ({ executor, command, help = ran, options = () => ({ outputPath, ...sdks }) }): TargetConfiguration => ({
                executor: executor === undefined ? 'nx:run-commands' : EXECUTORS[executor],
                ...(standalone && { parallelism: false }),
                ...extra,
                options: options(stated),
                metadata: { description: `Runs the ${verb} of the ${technology} project its ${manifest} declares through ${command}`, help: { command: help, example: {} } },
            }));
        const written = [
            ...(operations.pack === undefined ? [...Array.fromNullishOr(archive).map((extension) => `{options.outputPath}/*${extension}`), ...(offered.outputs?.(item.fields) ?? []).map((at) => templated(item.root)(posix.join(item.root, at)))] : ['{options.package}']),
            ...Record.keys(item.fields.packages ?? {}).map((folder) => posix.join('{projectRoot}', folder, '*')),
        ];
        const dependsOn = [...(pack === undefined ? [] : ['build--*']), ...required];
        const installed = Option.firstSomeOf([
            Option.map(Option.fromUndefinedOr(install), ({ command, help = ran, unpacked = false }): TargetConfiguration => ({
                executor: EXECUTORS.install,
                dependsOn: [unpacked ? `build--!(${technology})` : builder],
                inputs: RECEIVED,
                ...forwarded,
                metadata: { description: `Installs what build wrote in the run's configuration where its host loads it with ${command}`, help: { command: help, example: { args: [] } } },
            })),
            Option.filter(operated('install', { dependsOn: [builder, ...held], inputs: UNSTATED }), () => users.length > 0),
            Option.map(Array.head(held), (host): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [host], inputs: UNSTATED, metadata: { description: `Builds ${host.projects.join(', ')}, the host the result loads in, with its build target`, help: { command: ran, example: {} } } })),
        ]);
        const own: Record<string, TargetConfiguration> = Record.getSomes({
            build: operated('build', { ...(dependsOn.length > 0 && { dependsOn }), ...(written.length > 0 && { cache: true }), inputs: engined, outputs: written, ...forwarded }),
            typegen: operated('typegen', { inputs: UNSTATED }),
            check: Option.orElse(operated('check', { cache: true, inputs: engined, ...(required.length > 0 && { dependsOn: required }), outputs: [] }), () =>
                Option.fromUndefinedOr(operations.build).pipe(
                    Option.filter(() => standalone),
                    Option.map((): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [builder], inputs: engined, metadata: { description: `Checks the ${technology} project with its ${builder} compile`, help: { command: ran, example: {} } } })),
                ),
            ),
            test: Option.filter(operated('test', { cache: true, inputs: loaded, dependsOn: [`install--${technology}`], outputs: ['{options.report}'] }), () => hosting.length > 0),
            pack: operated('pack', { cache: true, inputs: engined, dependsOn: [builder], outputs: ['{options.archive}'] }),
            install: installed,
            serve: Option.map(Option.fromUndefinedOr(offered.serve), (command): TargetConfiguration => ({
                executor: EXECUTORS.serve,
                continuous: true,
                dependsOn: [`build--!(${technology})`],
                inputs: RECEIVED,
                metadata: { description: `Serves what build wrote to the running hosts that load it with ${command}, until the run ends`, help: { command: ran, example: {} } },
            })),
        });
        const attached = Option.map(Option.fromUndefinedOr(archive), (): TargetConfiguration => ({
            dependsOn: [packer, ...Array.match(item.dependents, { onEmpty: () => [], onNonEmpty: (dependents) => [{ projects: [...dependents], target: 'pack--*' }] })],
            inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }, { externalDependencies: [] }],
        }));
        const verbs: Verbs = { ...Record.map(own, (target) => ({ [technology]: target })), attach: Record.getSomes({ gh: attached }) };
        const released = Option.filter(Option.fromUndefinedOr(write), () => item.fields.version !== undefined);
        const published = Option.map(Option.fromUndefinedOr(publish), ({ store, command, credential }): TargetConfiguration => ({
            executor: EXECUTORS['release-publish'],
            dependsOn: [packer, '^nx-release-publish'],
            inputs: RECEIVED,
            options: { credential: settings.storeCredentials?.[technology] ?? credential, ...sdks },
            metadata: { technologies: [technology], description: `Publishes the ${archive} packages of the project to ${store} with ${command}, under the credential its credential option names`, help: { command: ran, example: { options: { dryRun: true } } } },
        }));
        const configuration: ProjectConfiguration = {
            root: item.root,
            name: item.fields.name,
            metadata: { technologies: [technology] },
            tags: [...(Option.isSome(released) ? release : []), ...(standalone ? [...Object.keys(UNREAL).map((os) => `os:${os}`), `host:${technology}`] : [])],
            ...Array.match(standalone ? linked : [], { onEmpty: () => ({}), onNonEmpty: (implicitDependencies) => ({ implicitDependencies }) }),
            ...Option.getOrUndefined(Option.map(released, () => ({ release: { version: { versionActions: `${plugin.name}/release/version-actions`, versionActionsOptions: { manifest } } } }))),
            targets: aggregated(verbs, technology, anchor, Record.getSomes({ 'nx-release-publish': published })),
        };
        return [item.file, { projects: { [item.root]: configuration } }] as const;
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    FILES,
    inferring(Options, run, function* (files, settings, context) {
        const anchor = anchored(context.workspaceRoot);
        const { declared, failures } = yield* read(files, anchor, context);
        const kept = declared.filter(({ fields }) => fields.installed !== true);
        const results = projects(kept, settings, context, anchor);
        const packaged = kept.map(({ root, fields }) => ({ root, named: Record.values(fields.packages ?? {}).map(Struct.get('project')) }));
        yield* link(context.workspaceRoot, ({ projects: graphed }) =>
            Array.cartesian(packaged, Record.toEntries(graphed))
                .filter(([{ named }, [, { name }]]) => name !== undefined && named.includes(name))
                .map(([{ root }, [target]]): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
        );
        return yield* Array.match(failures, { onEmpty: () => Effect.succeed(results), onNonEmpty: (refused) => Effect.fail(new AggregateCreateNodesError(refused, results)) });
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
