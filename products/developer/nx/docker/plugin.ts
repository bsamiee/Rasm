import { join, posix, relative, resolve } from 'node:path';
import { type CreateNodesResultArray, detectPackageManager, normalizePath } from '@nx/devkit';
import { getLockFileName, readModulePackageJson } from '@nx/devkit/internal';
import { within } from '@rasm/nx/files';
import { infer } from '@rasm/nx/inference';
import { Array, Config, Effect, FileSystem, Filter, Option, Record, Schema, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'package.json';
const ENGINE = 'docker';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    clients: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))),
    memory: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    disk: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
});

const Imaged = Schema.fromJsonString(
    Schema.Struct({
        dependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        devDependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        nx: Schema.Struct({
            metadata: Schema.Struct({ docker: Schema.Struct({ images: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, `**/${MANIFEST}`, Options, function* (files, { clients, ...sizes }, { workspaceRoot, holds, caching }) {
    const fs = yield* FileSystem.FileSystem;
    const sized = Object.entries(sizes)
        .map(([flag, size]) => `--${flag} ${size} `)
        .join('');
    const started = (forwarded: string) =>
        `mkdir -p "$COLIMA_HOME" && { colima status > /dev/null 2>&1 || { colima start --activate=false --ssh-config=false --mount none --port-forwarder grpc ${sized}--cpus "$(($(getconf _NPROCESSORS_ONLN) / 2))"${forwarded} && colima update && colima ssh -- sudo sh -c 'tune2fs -o discard "$(findmnt -nvo SOURCE -T /var/lib/docker)" && mount -o remount,discard /var/lib/docker'; }; }`;
    const engines = new Set(clients);
    const colima = {
        [`install--${ENGINE}`]: {
            command: started(' {args}'),
            inputs: [],
            metadata: {
                description: `Starts the Colima VM of profile COLIMA_PROFILE holding the Docker Engine DOCKER_HOST names on half the cores of this machine${UndefinedOr.match(sizes.disk, { onUndefined: () => '', onDefined: (size) => ` with a data disk capped at ${size} GiB` })}, in the COLIMA_HOME folder it creates first as Colima reads that variable only once the folder exists, returning once the engine answers and leaving the VM up after the run, with colima start where colima status finds no VM running, followed by colima update, which moves the guest's container runtime to its newest release, as the Colima core image pins an older Docker Engine, then by storing discard as a default mount option of the disk holding /var/lib/docker with tune2fs and remounting it with it, so blocks the VM frees return to this machine as it frees them`,
                help: { command: 'colima start --help', example: { args: ['--verbose'] } },
            },
        },
        [`clean--${ENGINE}`]: {
            options: {
                commands: [
                    ['sh', '-c', started('')],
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
                    'Starts the VM as install--docker does, then removes images no container uses and dangling build cache with docker image prune and docker builder prune, their blocks returning to this machine through the discard mount option that start sets on the disk holding /var/lib/docker, and under configuration cache deletes the VM with its data with colima delete --data, which needs no running VM, then the guest images and Lima assets Colima downloaded with colima prune --all',
                help: { command: 'colima delete --help', example: { args: [] } },
            },
        },
    };
    const service = {
        [`install--${ENGINE}`]: {
            command: 'docker version',
            inputs: [],
            metadata: {
                description: 'Confirms the Docker Engine DOCKER_HOST names, else the default socket the system service manager keeps running, answers, printing the client and engine versions and failing while the engine is down, with docker version',
                help: { command: 'docker version --help', example: { args: [] } },
            },
        },
    };
    const folder = (found: Option.Option<string>, below: string) =>
        found.pipe(
            Option.map((at) => normalizePath(relative(workspaceRoot, resolve(workspaceRoot, at, below)))),
            Option.filter(within),
        );
    const backed = Option.map(folder(yield* Config.option(Config.String('COLIMA_HOME')), '.'), (root) => ({ root, targets: colima }));
    const served = Option.map(folder(yield* Config.option(Config.String('CACHE_DIR')), ENGINE), (root) => ({ root, targets: service }));
    const engine = Option.map(
        Option.orElse(backed, () => served),
        ({ root, targets }): CreateNodesResultArray[number] => [MANIFEST, { projects: { [root]: { name: ENGINE, metadata: { technologies: [ENGINE] }, targets } } }],
    );
    const sources = files.filter((file) => holds(posix.dirname(file)));
    const pass = yield* caching<{ readonly sources: readonly string[]; readonly read: readonly { readonly file: string; readonly tagged: boolean; readonly images: Readonly<Record<string, string>> }[] }>({ modules: [import.meta.filename], extra: () => Effect.succeed(sources) });
    const reading = Effect.forEach(
        sources,
        Effect.fnUntraced(function* (file) {
            const { dependencies, devDependencies, nx } = yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), Schema.decodeEffect(Imaged));
            const named = Record.keys({ ...dependencies, ...devDependencies });
            const reached = Array.filterMap(
                named,
                Filter.try((name) => readModulePackageJson(name, [join(workspaceRoot, posix.dirname(file))])),
            );
            return { file, tagged: [...named, ...reached.flatMap(({ packageJson }) => Record.keys(packageJson.dependencies ?? {}))].some((name) => engines.has(name)), images: nx.metadata.docker.images };
        }),
        { concurrency: 'unbounded' },
    );
    const { read } = yield* pass.recall(MANIFEST, reading.pipe(Effect.map((held) => ({ sources: [getLockFileName(detectPackageManager(workspaceRoot)), ...sources], read: held }))));
    return [
        ...Option.toArray(engine),
        ...read.filter(({ tagged }) => tagged).map(({ file }): CreateNodesResultArray[number] => [file, { projects: { [posix.dirname(file)]: { tags: ['host:docker'] } } }]),
        ...read
            .filter(({ images }) => !Record.isEmptyRecord(images))
            .map(({ file, images }): CreateNodesResultArray[number] => [
                file,
                { projects: { [posix.dirname(file)]: { metadata: { technologies: [ENGINE] }, targets: { [`upgrade--${ENGINE}`]: { options: { images }, inputs: [], metadata: { help: { command: 'regctl tag ls --help', example: { options: { dryRun: true } } } } } } } } },
            ]),
    ];
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
