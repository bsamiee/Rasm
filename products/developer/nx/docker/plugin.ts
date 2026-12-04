import { join, posix, resolve } from 'node:path';
import { type CreateNodesResultArray, detectPackageManager, readJsonFile } from '@nx/devkit';
import { getLockFileName, type PackageJson, readModulePackageJson } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { Array, Config, Effect, Option, Record, Schema, UndefinedOr } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    clients: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))),
    memory: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    disk: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
});

const Docker = Schema.Struct({ images: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/package.json', function* (files, { workspaceRoot, options, isProject, relativize, memoize }) {
    const { clients, ...sizes } = yield* Schema.decodeUnknownEffect(Options)(options);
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
                description: 'Starts the Colima VM on half the cores where none runs, updates its container runtime, mounts /var/lib/docker with discard so freed blocks return to this machine, and leaves it running',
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
                description: 'Starts the VM as install--docker does, then removes images no container uses and dangling build cache, and under configuration cache deletes the VM with its data and every asset Colima downloaded',
                help: { command: 'colima delete --help', example: { args: [] } },
            },
        },
    };
    const service = {
        'install--docker': {
            command: 'docker version',
            inputs: [],
            metadata: {
                description: 'Confirms the Docker Engine at DOCKER_HOST or the default socket answers, with docker version',
                help: { command: 'docker version --help', example: { args: [] } },
            },
        },
    };
    const [home, cache] = yield* Effect.all([Config.option(Config.String('COLIMA_HOME')), Config.option(Config.String('CACHE_DIR'))]);
    const engines = [...Option.toArray(home).map((at) => [at, colima] as const), ...Option.toArray(cache).map((at) => [join(at, 'docker'), service] as const)];
    const engine = engines.map(([at, targets]) => [relativize(resolve(workspaceRoot, at)), targets] as const).find(([root]) => isContainedRelativePath(root));
    const sources = files.filter((file) => isProject(posix.dirname(file)));
    const listed = Effect.forEach(
        sources,
        Effect.fnUntraced(function* (file) {
            const { dependencies, devDependencies, nx } = readJsonFile<Partial<PackageJson>>(join(workspaceRoot, file));
            const { images } = yield* Schema.decodeUnknownEffect(Docker)(nx?.metadata?.['docker'] ?? {});
            const names = Record.keys({ ...dependencies, ...devDependencies });
            const required = names.flatMap((name) => Record.keys(UndefinedOr.liftThrowable(readModulePackageJson)(name, [join(workspaceRoot, posix.dirname(file))])?.packageJson.dependencies ?? {}));
            return { file, tagged: Array.intersection(clients, [...names, ...required]).length > 0, images };
        }),
    ).pipe(Effect.map((read) => ({ read, sources: [getLockFileName(detectPackageManager(workspaceRoot)), ...sources] })));
    const { read } = yield* memoize('package.json', listed, () => Effect.succeed(sources));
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
