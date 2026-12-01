import { join, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext, DependencyType, normalizePath, type ProjectConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { combineGlobPatterns } from '@nx/devkit/internal';
import { above, aggregated, type Anchor, anchored, executors, inferring, inside, line, linking, manifested, namedInput, tagged, templated, type Verbs } from '@rasm/nx/inference';
import { Folder, run } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Function, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import collection from '#/executors.json' with { type: 'json' };
import { FOLDERS, HOSTS, type Host, routed } from '#/host-packages';
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXECUTORS = executors(plugin.name, collection.executors);
const PACKAGE = 'package.json';
const FILES = combineGlobPatterns(Array.dedupe([...HOSTS.map(({ manifest }) => `**/${manifest}`), `**/${PACKAGE}`]));
const UPSTREAM = { dependentTasksOutputFiles: '**/*' } as const;
const RECEIVED: NonNullable<TargetConfiguration['inputs']> = [UPSTREAM, { externalDependencies: [] }];
const DONE = { typegen: 'Writes the compile database of', check: 'Checks', test: 'Tests', pack: 'Packs', install: 'Installs' } as const satisfies Record<keyof NonNullable<Host['operations']>, string>;
const UNSTATED: NonNullable<TargetConfiguration['inputs']> = ['default', '^default', { externalDependencies: [] }];

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.String),
        storeCredentials: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        nativeSdks: Schema.optionalKey(Schema.Record(Schema.String, Schema.Array(Folder))),
    }).annotate({
        description:
            'outputPath: workspace folder each host package is written to, {projectName} naming the project, absent writes where the host tool writes in the project. storeCredentials: environment variable holding the store credential per technology, absent naming the variable of the host row (Blender: BLENDER_EXTENSIONS_TOKEN, Yak: YAK_TOKEN, Chrome: CHROME_WEB_STORE_TOKEN, an OAuth access token of scope chromewebstore beside CHROME_WEB_STORE_PUBLISHER naming the publisher), a publish whose variable is unset naming it and succeeding. nativeSdks: version header of each C++ SDK per technology whose lib folder stubs list the install names a package can link, a .yak linking one packing under the Rhino release its header states and refusing to publish under an older tag, an unset variable naming no SDK',
    }),
) {}

const Requirements = Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Member = Schema.fromJsonString(Schema.Struct({ name: Schema.String, dependencies: Requirements, devDependencies: Requirements, optionalDependencies: Requirements, peerDependencies: Requirements })).annotate({
    description: 'The name of a workspace package.json and the packages each of its dependency fields requires',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (files: readonly string[], anchor: Anchor, context: CreateNodesContext) {
    const fs = yield* FileSystem.FileSystem;
    const { workspaceRoot } = context;
    const [packages, manifests] = Array.partition(files, (file) => Result.liftPredicate(file, (at) => posix.basename(at) === PACKAGE, Function.identity));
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
                Effect.flatMap((text) => routed(file, text)),
                Effect.mapError((error): [string, Error] => [file, error]),
            ),
        { concurrency: 'unbounded' },
    );
    const [declared, refused] = yield* Effect.partition(
        Array.getSomes(held),
        Effect.fnUntraced(
            function* ({ file, host, fields }) {
                const root = posix.join(file, posix.relative(host.manifest, '.'));
                const [lock, stated] = yield* Effect.all([Effect.findFirst(Array.cartesianWith(above(root), Array.fromNullishOr(host.build?.lock), posix.join), (at) => fs.exists(join(workspaceRoot, at))), manifested(workspaceRoot, root)]);
                return { file, root, named: namedInput(root, context), fields, host, stated, dependents: dependents[root] ?? [], lock };
            },
            (effect, { file }) => Effect.mapError(effect, (error): [string, Error] => [file, error]),
        ),
        { concurrency: 'unbounded' },
    );
    return { declared, failures: [...undecoded, ...unread, ...refused] };
});

const placed = (operation: keyof typeof FOLDERS) => `{options.outputPath}/${FOLDERS[operation]}`;

const projects = (declared: Effect.Success<ReturnType<typeof read>>['declared'], settings: Options, context: CreateNodesContext, anchor: Anchor) => {
    const identified = ['node', normalizePath(relative(anchor.workspaceRoot, fileURLToPath(import.meta.resolve('#/engine'))))];
    const hosts = Function.memoize((item: (typeof declared)[number]) =>
        item.fields.folders === undefined ? declared.filter((other) => (other.fields.folders ?? []).some((folder) => inside(posix.join(other.root, folder))(item.root)) && !(other.fields.references ?? []).some((reference) => reference.name === item.fields.name && !reference.enabled)) : [item],
    );
    const uses = Function.memoize((item: (typeof declared)[number]) => declared.filter((other) => other !== item && (item.fields.references ?? []).some((reference) => reference.enabled && reference.name === other.fields.name)));
    const [ran, release] = [`${anchor.exec} nx run --help`, tagged(context.nxJsonConfiguration)];
    return declared.map((item) => {
        const users = declared.filter((other) => !hosts(item).includes(other) && uses(other).includes(item));
        const loading = Array.dedupe([...hosts(item), ...users]);
        const hosting = loading.filter((other) => other !== item);
        const offered: Host = item.fields.folders === undefined && item.host.standalone === true && hosting.length === 0 ? Struct.omit(item.host, ['archive', 'build', 'operations', 'publish']) : item.host;
        const { technology, archive, platforms = [], standalone = false, configurations = [], build, operations = {}, install, publish, write, output } = offered;
        const forwarded = Array.match(configurations, { onEmpty: () => ({}), onNonEmpty: (names) => ({ configurations: Record.fromIterableWith(names, (name) => [name, {}] as const) }) });
        const manifest = posix.relative(item.root, item.file);
        const packages = item.fields.packages ?? {};
        const linked = Array.dedupe([...declared.filter((other) => other !== item && hosts(other).includes(item)), ...uses(item)].map((other) => other.fields.name));
        const outputPath = settings.outputPath ?? posix.join('{projectRoot}', output);
        const sdks = Array.match(settings.nativeSdks?.[technology] ?? [], { onEmpty: () => ({}), onNonEmpty: (nativeSdks) => ({ nativeSdks }) });
        const options = standalone ? { outputPath, descriptor: item.file, hosts: loading.map((other) => other.file), dependencies: uses(item).map((other) => other.file), ...(Record.isEmptyRecord(packages) ? {} : { packages }) } : { outputPath, ...sdks };
        const inputs: NonNullable<TargetConfiguration['inputs']> = [
            item.named,
            `^${item.named}`,
            ...Array.fromNullishOr(build?.pack).map(() => UPSTREAM),
            ...Option.toArray(item.lock).map((lock) => `{workspaceRoot}/${lock}`),
            ...Array.fromNullishOr(build?.runtime).flatMap((runtimes) => runtimes.map((runtime) => ({ runtime }))),
            ...loading.filter((other) => other.host.engine !== undefined).map((other) => ({ runtime: line([...identified, other.file]) })),
            { externalDependencies: [] },
        ];
        const engined: NonNullable<TargetConfiguration['inputs']> = [...inputs, ...hosting.map((other) => UndefinedOr.match(other.host.engine, { onUndefined: () => `{workspaceRoot}/${other.file}`, onDefined: ({ fields }) => ({ json: `{workspaceRoot}/${other.file}`, fields: [...fields] }) }))];
        const loaded: NonNullable<TargetConfiguration['inputs']> = [...inputs, ...hosting.map((other) => ({ input: other.named, projects: other.fields.name }))];
        const required = Array.match(
            uses(item).filter((other) => !hosts(other).includes(item)),
            { onEmpty: () => [], onNonEmpty: (needed) => [{ projects: needed.map((other) => other.fields.name), target: 'install' }] },
        );
        const builder = UndefinedOr.match(build, { onUndefined: () => 'build', onDefined: () => `build--${technology}` });
        const packer = UndefinedOr.match(operations.pack, { onUndefined: () => builder, onDefined: () => `pack--${technology}` });
        const held = Array.match(
            hosts(item).filter((other) => other.host.build !== undefined),
            { onEmpty: () => [], onNonEmpty: (holders) => [{ projects: holders.map((other) => other.fields.name), target: 'build' }] },
        );
        const operated = (verb: keyof NonNullable<Host['operations']>, extra: TargetConfiguration<Readonly<Record<string, unknown>>>) =>
            Option.zipWith(Option.fromUndefinedOr(build), Option.fromUndefinedOr(operations[verb]), ({ executor }, command): TargetConfiguration => ({
                executor: EXECUTORS[executor],
                parallelism: false,
                ...extra,
                options: { ...options, operation: verb, ...extra.options },
                metadata: { description: `${DONE[verb]} the ${technology} project its ${manifest} declares with ${command}`, help: { command: ran, example: { options: { operation: verb } } } },
            }));
        const written = [
            ...UndefinedOr.match(operations.pack, {
                onUndefined: () => [...Array.fromNullishOr(archive).map((extension) => `{options.outputPath}/*${extension}`), ...(build?.outputs?.(item.fields) ?? []).map((at) => templated(item.root)(posix.join(item.root, at)))],
                onDefined: () => [placed('build')],
            }),
            ...Record.keys(packages).map((folder) => posix.join('{projectRoot}', folder, '*')),
        ];
        const installed = Option.firstSomeOf([
            Option.map(Option.fromUndefinedOr(install), ({ command, help = ran, unpacked = false }): TargetConfiguration => ({
                executor: EXECUTORS.install,
                dependsOn: [unpacked ? `build--!(${technology})` : builder],
                inputs: RECEIVED,
                ...forwarded,
                metadata: { description: `Installs what build wrote in the run's configuration where its host loads it with ${command}`, help: { command: help, example: { args: [] } } },
            })),
            Option.filter(operated('install', { dependsOn: [builder, ...held], inputs: UNSTATED, options: { users: users.map((other) => other.file) } }), () => Array.isReadonlyArrayNonEmpty(users)),
            Option.map(Array.head(held), (host): TargetConfiguration => ({ executor: 'nx:noop', dependsOn: [host], inputs: UNSTATED, metadata: { description: `Builds ${host.projects.join(', ')}, the host the result loads in, with its build target`, help: { command: ran, example: { options: {} } } } })),
        ]);
        const own: Record<string, TargetConfiguration> = Record.getSomes({
            build: Option.map(Option.fromUndefinedOr(build), ({ executor, command, help = ran, pack }): TargetConfiguration => ({
                executor: EXECUTORS[executor],
                ...Array.match([...Array.fromNullishOr(pack).map(() => 'build--*'), ...required], { onEmpty: () => ({}), onNonEmpty: (dependsOn) => ({ dependsOn }) }),
                options,
                ...(standalone && { parallelism: false }),
                ...(written.length > 0 && { cache: true }),
                inputs: engined,
                outputs: written,
                ...forwarded,
                metadata: { description: `Builds the ${technology} project its ${manifest} declares with ${command}`, help: { command: help, example: { options: { outputPath } } } },
            })),
            typegen: operated('typegen', { inputs: UNSTATED }),
            check: Option.firstSomeOf([
                operated('check', { cache: true, inputs: engined, ...Array.match(required, { onEmpty: () => ({}), onNonEmpty: (dependsOn) => ({ dependsOn }) }), outputs: [] }),
                Option.as(
                    Option.filter(Option.fromUndefinedOr(build), () => standalone),
                    { executor: 'nx:noop', dependsOn: [builder], inputs: engined, metadata: { description: `Checks the ${technology} project with its ${builder} compile`, help: { command: ran, example: { options: {} } } } },
                ),
            ]),
            test: Option.filter(operated('test', { cache: true, inputs: loaded, dependsOn: [`install--${technology}`], outputs: [placed('test')] }), () => Array.isReadonlyArrayNonEmpty(hosting)),
            pack: operated('pack', { cache: true, inputs: engined, dependsOn: [builder], outputs: [placed('pack')] }),
            install: installed,
            serve: Option.map(Option.fromUndefinedOr(offered.serve), ({ command }): TargetConfiguration => ({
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
            metadata: {
                description: `Uploads the files ${packer} wrote, with the visible files the pack targets of each package requiring the project wrote, to the GitHub release of the tag nx release made for the project at the checked-out commit with gh release upload, creating that release with gh release create where none exists`,
            },
        }));
        const verbs: Verbs = { ...Record.map(own, (target) => ({ [technology]: target })), attach: Record.getSomes({ gh: attached }) };
        const released = Option.filter(Option.fromUndefinedOr(write), () => item.fields.version !== undefined);
        const stored = Option.map(Option.fromUndefinedOr(publish), ({ store, command, credential }) => ({ store, command, variable: settings.storeCredentials?.[technology] ?? credential }));
        const published = Option.map(stored, ({ store, command, variable }): TargetConfiguration => ({
            executor: EXECUTORS['release-publish'],
            dependsOn: [packer, '^nx-release-publish'],
            inputs: RECEIVED,
            options: { credential: variable, ...sdks },
            metadata: { technologies: [technology], description: `Publishes the ${archive} packages of the project to ${store} with ${command}, under the credential ${variable} holds`, help: { command: ran, example: { options: { dryRun: true } } } },
        }));
        const configuration: ProjectConfiguration = {
            root: item.root,
            name: item.fields.name,
            metadata: { technologies: [technology] },
            tags: [...(Option.isSome(released) ? release : []), ...platforms.map((os) => `os:${os}`), ...(item.host.hosted === true ? [`host:${technology}`] : [])],
            ...Array.match(standalone ? linked : [], { onEmpty: () => ({}), onNonEmpty: (implicitDependencies) => ({ implicitDependencies }) }),
            ...Option.getOrUndefined(Option.map(released, () => ({ release: { version: { versionActions: `${plugin.name}/release/version-actions`, versionActionsOptions: { manifest } } } }))),
            targets: aggregated(verbs, item.stated, technology, anchor, Record.getSomes({ 'nx-release-publish': published })),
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
        const packaged = kept.map(({ root, host, fields }) => ({ root, named: host.standalone === true ? Record.values(fields.packages ?? {}).map(Struct.get('project')) : [] }));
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
