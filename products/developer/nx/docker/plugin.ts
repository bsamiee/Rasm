import { join, posix, relative, resolve } from 'node:path';
import { type CreateNodes, type CreateNodesResultArray, detectPackageManager, hashArray, normalizePath } from '@nx/devkit';
import { getLockFileName, readModulePackageJson } from '@nx/devkit/internal';
import { aggregated, anchored, caching, executors, inferring, within } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Config, Effect, FileSystem, Option, Record, Schema } from 'effect';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const ENGINE = 'docker';
const IMAGES = 'nx.metadata.docker.images';
const EXECUTORS = executors(plugin.name, collection.executors);

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    clients: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))),
    memory: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    disk: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
}).annotate({
    description: 'clients: engine client packages whose dependents, direct or through one of their dependencies, take tag host:docker. memory and disk: GiB of memory and of data disk install--docker starts the Colima VM with, absent leaving the size Colima defaults to',
});

const Imaged = Schema.fromJsonString(
    Schema.Struct({
        dependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        devDependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        nx: Schema.optionalKey(Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ docker: Schema.optionalKey(Schema.Struct({ images: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) })) })) })),
    }),
).annotate({
    description: `The dependencies, devDependencies, and ${IMAGES} of a package.json: a package requiring an engine client of option clients, itself or through one of its dependencies, takes tag host:docker, and one naming images takes upgrade--docker`,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodes = inferring(Options, run, function* (files, { clients, memory, disk }, { workspaceRoot }) {
    const [fs, anchor] = [yield* FileSystem.FileSystem, anchored(workspaceRoot)];
    const sized = [...Option.toArray(Option.fromUndefinedOr(memory)).map((size) => `--memory ${size}`), ...Option.toArray(Option.fromUndefinedOr(disk)).map((size) => `--disk ${size}`)];
    const engines = new Set(clients);
    const colima = {
        install: {
            [ENGINE]: {
                command: `mkdir -p "$COLIMA_HOME" && { colima status > /dev/null 2>&1 || { colima start --activate=false --ssh-config=false --mount none --port-forwarder grpc ${sized.map((flag) => `${flag} `).join('')}--cpus "$(($(getconf _NPROCESSORS_ONLN) / 2))" && colima update; }; } && colima ssh -- sudo sh -c 'tune2fs -o discard "$(findmnt -nvo SOURCE -T /var/lib/docker)" && mount -o remount,discard /var/lib/docker'`,
                inputs: [{ externalDependencies: [] }],
                metadata: {
                    description: `Starts the Colima VM of profile COLIMA_PROFILE holding the Docker Engine DOCKER_HOST names on half the cores of this machine${Option.match(Option.fromUndefinedOr(disk), { onNone: () => '', onSome: (size) => ` with a data disk capped at ${size} GiB` })}, in the COLIMA_HOME folder it creates first as Colima reads that variable only once the folder exists, returning once the engine answers and leaving the VM up after the run, with colima start where colima status finds no VM running followed by colima update, which moves the guest's container runtime to its newest release, as the Colima core image pins an older Docker Engine, then stores discard as a default mount option of the disk holding /var/lib/docker with tune2fs and remounts it with it, so blocks the VM frees return to this machine as it frees them`,
                    help: { command: 'colima start --help', example: { args: ['--verbose'] } },
                },
            },
        },
        clean: {
            [ENGINE]: {
                dependsOn: [`install--${ENGINE}`],
                options: {
                    commands: [
                        ['docker', 'image', 'prune', '--all', '--force'],
                        ['docker', 'builder', 'prune', '--force'],
                    ],
                },
                configurations: {
                    cache: {
                        commands: [
                            ['colima', 'delete', '--data', '--force'],
                            ['colima', 'prune', '--all', '--force'],
                        ],
                    },
                },
                metadata: {
                    description:
                        'Removes images no container uses and dangling build cache with docker image prune and docker builder prune, their blocks returning to this machine through the discard mount option install--docker sets on the disk holding /var/lib/docker, and under configuration cache deletes the VM with its data with colima delete --data, then the guest images and Lima assets Colima downloaded with colima prune --all',
                    help: { command: 'colima delete --help', example: { args: [] } },
                },
            },
        },
    };
    const service = {
        install: {
            [ENGINE]: {
                command: 'docker version',
                inputs: [{ externalDependencies: [] }],
                metadata: {
                    description: 'Confirms the Docker Engine DOCKER_HOST names, else the default socket the system service manager keeps running, answers, printing the client and engine versions and failing while the engine is down, with docker version',
                    help: { command: 'docker version --help', example: { args: [] } },
                },
            },
        },
    };
    const folder = (found: Option.Option<string>, below: string) =>
        found.pipe(
            Option.map((at) => normalizePath(relative(workspaceRoot, resolve(workspaceRoot, at, below)))),
            Option.filter(within),
        );
    const backed = Option.map(folder(yield* Config.option(Config.String('COLIMA_HOME')), '.'), (root) => ({ root, verbs: colima }));
    const served = Option.map(folder(yield* Config.option(Config.String('CACHE_DIR')), ENGINE), (root) => ({ root, verbs: service }));
    const engine = Option.map(
        Option.orElse(backed, () => served),
        ({ root, verbs }) => [MANIFEST, { projects: { [root]: { root, name: ENGINE, targets: aggregated(verbs, {}, ENGINE, anchor) } } }] as const,
    );
    const sources = files.filter((file) => anchor.holds(posix.dirname(file)));
    const pass = yield* caching<{ readonly sources: readonly string[]; readonly read: readonly { readonly file: string; readonly tagged: boolean; readonly imaged: boolean }[] }>({ name: 'docker.hash', modules: [import.meta.url], options: clients });
    const reading = Effect.forEach(
        sources,
        Effect.fnUntraced(function* (file) {
            const { dependencies, devDependencies, nx } = yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), Schema.decodeEffect(Imaged));
            const named = Record.keys({ ...dependencies, ...devDependencies });
            const reached = Array.getSomes(named.map((name) => Option.liftThrowable(readModulePackageJson)(name, [join(workspaceRoot, posix.dirname(file))])));
            return { file, tagged: [...named, ...reached.flatMap(({ packageJson }) => Record.keys(packageJson.dependencies ?? {}))].some((name) => engines.has(name)), imaged: !Record.isEmptyRecord(nx?.metadata?.docker?.images ?? {}) };
        }),
        { concurrency: 'unbounded' },
    );
    const { read } = yield* pass.recall(hashArray(sources), reading.pipe(Effect.map((held) => ({ sources: [getLockFileName(detectPackageManager(workspaceRoot)), ...sources], read: held }))));
    const upgrade = {
        [ENGINE]: {
            executor: EXECUTORS.upgrade,
            inputs: [{ externalDependencies: [] }],
            metadata: {
                description: `Moves the tag of each image ${IMAGES} names to the newest tag regctl tag ls lists for its repository in the same form, the same leading v, count of version numbers, and text after them`,
                help: { command: 'regctl tag ls --help', example: { options: { dryRun: true } } },
            },
        },
    };
    return [
        ...Option.toArray(engine),
        ...read
            .filter(({ tagged, imaged }) => tagged || imaged)
            .map(({ file, tagged, imaged }): CreateNodesResultArray[number] => [file, { projects: { [posix.dirname(file)]: { root: posix.dirname(file), ...(tagged && { tags: ['host:docker'] }), ...(imaged && { targets: aggregated({ upgrade }, {}, ENGINE, anchor) }) } } }]),
    ];
});

const createNodes: CreateNodes = [`**/${MANIFEST}`, nodes];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes, IMAGES, Imaged };
