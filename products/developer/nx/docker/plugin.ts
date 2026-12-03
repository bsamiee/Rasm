import { join, posix, relative, resolve } from 'node:path';
import { type CreateNodesResultArray, detectPackageManager, normalizePath, readJsonFile } from '@nx/devkit';
import { getLockFileName, type PackageJson, readModulePackageJson } from '@nx/devkit/internal';
import { within } from '@rasm/nx/files';
import { infer } from '@rasm/nx/inference';
import { Array, Config, Effect, Option, Record, Schema, UndefinedOr } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    clients: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))),
    memory: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    disk: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
});

const Docker = Schema.Struct({ images: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/package.json', Options, function* (files, { clients, ...sizes }, { workspaceRoot, isProject, caching }) {
    const flags = Object.entries(sizes)
        .map(([flag, size]) => `--${flag} ${size} `)
        .join('');
    const start = (args: string) =>
        `mkdir -p "$COLIMA_HOME" && { colima status > /dev/null 2>&1 || { colima start --activate=false --ssh-config=false --mount none --port-forwarder grpc ${flags}--cpus "$(($(getconf _NPROCESSORS_ONLN) / 2))"${args} && colima update && colima ssh -- sudo sh -c 'tune2fs -o discard "$(findmnt -nvo SOURCE -T /var/lib/docker)" && mount -o remount,discard /var/lib/docker'; }; }`;
    const colima = {
        'install--docker': {
            command: start(' {args}'),
            inputs: [],
            metadata: {
                description: `Starts the Colima VM of profile COLIMA_PROFILE holding the Docker Engine DOCKER_HOST names on half the cores of this machine${sizes.disk === undefined ? '' : ` with a data disk capped at ${sizes.disk} GiB`}, in the COLIMA_HOME folder it creates first as Colima reads that variable only once the folder exists, returning once the engine answers and leaving the VM up after the run, with colima start where colima status finds no VM running, followed by colima update, which moves the guest's container runtime to its newest release, as the Colima core image pins an older Docker Engine, then by storing discard as a default mount option of the disk holding /var/lib/docker with tune2fs and remounting it with it, so blocks the VM frees return to this machine as it frees them`,
                help: { command: 'colima start --help', example: { args: ['--verbose'] } },
            },
        },
        'clean--docker': {
            options: {
                commands: [
                    ['sh', '-c', start('')],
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
        'install--docker': {
            command: 'docker version',
            inputs: [],
            metadata: {
                description: 'Confirms the Docker Engine DOCKER_HOST names, else the default socket the system service manager keeps running, answers, printing the client and engine versions and failing while the engine is down, with docker version',
                help: { command: 'docker version --help', example: { args: [] } },
            },
        },
    };
    const [home, cache] = yield* Effect.all([Config.option(Config.String('COLIMA_HOME')), Config.option(Config.String('CACHE_DIR'))]);
    const engines = [...Option.toArray(home).map((at) => [at, colima] as const), ...Option.toArray(cache).map((at) => [join(at, 'docker'), service] as const)];
    const engine = engines.map(([at, targets]) => [normalizePath(relative(workspaceRoot, resolve(workspaceRoot, at))), targets] as const).find(([root]) => within(root));
    const sources = files.filter((file) => isProject(posix.dirname(file)));
    const pass = yield* caching<{ readonly sources: readonly string[]; readonly read: readonly { readonly file: string; readonly tagged: boolean; readonly images: Readonly<Record<string, string>> }[] }>({ modules: [import.meta.filename], extra: () => Effect.succeed(sources) });
    const reading = Effect.forEach(
        sources,
        Effect.fnUntraced(function* (file) {
            const { dependencies, devDependencies, nx } = readJsonFile<Partial<PackageJson>>(join(workspaceRoot, file));
            const { images } = yield* Schema.decodeUnknownEffect(Docker)(nx?.metadata?.['docker'] ?? {});
            const names = Record.keys({ ...dependencies, ...devDependencies });
            const required = names.flatMap((name) => Record.keys(UndefinedOr.liftThrowable(readModulePackageJson)(name, [join(workspaceRoot, posix.dirname(file))])?.packageJson.dependencies ?? {}));
            return { file, tagged: Array.intersection(clients, [...names, ...required]).length > 0, images };
        }),
    );
    const { read } = yield* pass.recall('package.json', reading.pipe(Effect.map((manifests) => ({ sources: [getLockFileName(detectPackageManager(workspaceRoot)), ...sources], read: manifests }))));
    return [
        ...Array.fromNullishOr(engine).map(([root, targets]): CreateNodesResultArray[number] => ['package.json', { projects: { [root]: { name: 'docker', metadata: { technologies: ['docker'] }, targets } } }]),
        ...read.flatMap(({ file, tagged, images }) =>
            [...(tagged ? [{ tags: ['host:docker'] }] : []), ...(Record.isEmptyRecord(images) ? [] : [{ metadata: { technologies: ['docker'] }, targets: { 'upgrade--docker': { options: { images }, inputs: [], metadata: { help: { command: 'regctl tag ls --help', example: { options: { dryRun: true } } } } } } }])].map(
                (project): CreateNodesResultArray[number] => [file, { projects: { [posix.dirname(file)]: project } }],
            ),
        ),
    ];
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
