import { join, posix, resolve } from 'node:path';
import { env } from 'node:process';
import { detectPackageManager, escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getLockFileName, readModulePackageJson } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Effect, Option, Record, Schema, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Prepared {
    readonly lockfile: string;
    readonly configSet: ReadonlySet<string>;
    readonly dockerfilesByRoot: Readonly<Record<string, readonly string[]>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE_ENV_VARS = ['COLIMA_HOME', 'CACHE_DIR'] as const;
const DEFAULT_CLIENTS = ['testcontainers', '@pulumi/docker'] as const;
const DEFAULT_TAG = 'docker';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
        tag: Schema.optionalKey(Schema.NonEmptyString),
        memory: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        disk: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        installTargetName: Schema.optionalKey(Schema.NonEmptyString),
        cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeDockerTargetName: Schema.optionalKey(Schema.NonEmptyString),
        upgradeTargetName: Schema.optionalKey(Schema.NonEmptyString),
    }),
) {}

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        dependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        devDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        nx: Schema.optionalKey(
            Schema.Struct({
                metadata: Schema.optionalKey(
                    Schema.Struct({
                        docker: Schema.optionalKey(
                            Schema.Struct({
                                images: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
                            }),
                        ),
                    }),
                ),
            }),
        ),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDockerfile = (file: string) => {
    const name = posix.basename(file);
    return name === 'Dockerfile' || name.startsWith('Dockerfile.');
};

const dockerfileGlobs = (root: string): readonly string[] => {
    const base = escapeGlob(posix.join(root, 'Dockerfile'));
    return [base, `${base}.*`];
};

const readEnv = (name: string) => Option.fromNullishOr(env[name]).pipe(Option.filter(String.isNonEmpty));

const buildEngineProject = (workspaceRoot: string, relativize: (at: string) => string, isContained: (rel: string) => boolean, options: Options) => {
    const flags = [...(options.memory === undefined ? [] : [`--memory ${options.memory} `]), ...(options.disk === undefined ? [] : [`--disk ${options.disk} `])].join('');
    const start = (args: string) =>
        `mkdir -p "$COLIMA_HOME" && { colima status > /dev/null 2>&1 || { colima start --activate=false --ssh-config=false --mount none --port-forwarder grpc ${flags}--cpus "$(c=$(getconf _NPROCESSORS_ONLN); [ "$c" -gt 1 ] && echo $((c / 2)) || echo 1)"${args} && colima update && colima ssh -- sudo sh -c 'tune2fs -o discard "$(findmnt -nvo SOURCE -T /var/lib/docker)" && mount -o remount,discard /var/lib/docker'; }; }`;
    const base = { name: 'docker', metadata: { technologies: ['docker'] } };
    const colimaProject = {
        ...base,
        targets: [
            {
                verb: 'install',
                technology: 'docker',
                target: {
                    executor: 'nx:run-commands',
                    options: { command: start(' {args}') },
                    inputs: [],
                    metadata: {
                        description: 'Starts the Colima VM on half the cores where none runs, updates its container runtime, mounts /var/lib/docker with discard so freed blocks return to this machine, and leaves it running',
                        help: { command: 'colima start --help', example: { args: ['--verbose'] } },
                    },
                } satisfies TargetConfiguration,
            },
        ],
        clean: {
            commands: [['sh', '-c', start('')] as const, ['docker', 'image', 'prune', '--all', '--force'] as const, ['docker', 'builder', 'prune', '--force'] as const],
            configurations: { cache: { commands: [['colima', 'delete', '--data', '--force'] as const, ['colima', 'prune', '--all', '--force'] as const] } },
            metadata: {
                description: 'Starts the VM as install does, then removes images no container uses and dangling build cache, and under configuration cache deletes the VM with its data and every asset Colima downloaded',
                help: { command: 'colima delete --help', example: { args: [] } },
            },
        },
    };
    const serviceProject = {
        ...base,
        targets: [
            {
                verb: 'install',
                technology: 'docker',
                target: {
                    executor: 'nx:run-commands',
                    options: { command: 'docker version' },
                    inputs: [],
                    metadata: {
                        description: 'Confirms the Docker Engine at DOCKER_HOST or the default socket answers, with docker version',
                        help: { command: 'docker version --help', example: { args: [] } },
                    },
                } satisfies TargetConfiguration,
            },
        ],
    };
    const candidates = [...Option.toArray(readEnv('COLIMA_HOME')).map((at) => [at, colimaProject] as const), ...Option.toArray(readEnv('CACHE_DIR')).map((at) => [join(at, 'docker'), serviceProject] as const)];
    return candidates.map(([at, project]) => [relativize(resolve(workspaceRoot, at)), project] as const).find(([root]) => isContained(root) && root !== '.');
};

const buildUpgradeRow = (upgradeExecutor: string, hasImages: boolean, dockerfiles: readonly string[]) => ({
    verb: 'upgrade' as const,
    tool: 'docker',
    target: {
        executor: upgradeExecutor,
        inputs: [...(hasImages ? [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }] : []), ...dockerfiles.map((dockerfile) => posix.join('{workspaceRoot}', escapeGlob(dockerfile)))],
        metadata: {
            description: 'Upgrades image tag pins in nx.metadata.docker.images and Dockerfile FROM instructions via regctl',
            help: { command: 'regctl tag ls --help', example: { options: { dryRun: true } } },
        },
    } satisfies TargetConfiguration,
});

const inspectPackageManifest = (file: string, options: Options, workspaceRoot: string, readJson: <A>(at: string, schema: Schema.Decoder<A, never>) => Option.Option<A>, upgradeExecutor: string, prepared: Prepared) => {
    const root = posix.dirname(file);
    const parsed = Option.getOrElse(readJson(file, PackageManifest), (): PackageManifest => ({}));
    const names = Record.keys({ ...parsed.dependencies, ...parsed.devDependencies });
    const resolveModule = Option.liftThrowable(readModulePackageJson);
    const resolvedModules = Array.getSomes(names.map((name) => resolveModule(name, [join(workspaceRoot, root)])));
    const transitiveNames = resolvedModules.flatMap(({ packageJson }) => Record.keys(packageJson.dependencies ?? {}));
    const tagged = Array.intersection(options.clients ?? DEFAULT_CLIENTS, [...names, ...transitiveNames]).length > 0;
    const dockerfiles = prepared.dockerfilesByRoot[root] ?? [];
    const hasImages = !Record.isEmptyRecord(parsed.nx?.metadata?.docker?.images ?? {});
    const hasUpgrade = hasImages || dockerfiles.length > 0;
    const sources = Array.dedupe([escapeGlob(file), escapeGlob(prepared.lockfile)]);
    const listings = dockerfileGlobs(root);
    const installed = Array.dedupe(resolvedModules.map(Struct.get('path')));
    if (!tagged && !hasUpgrade) {
        return { sources, listings, installed };
    }
    return {
        projects: {
            [root]: {
                ...(tagged && { tags: [options.tag ?? DEFAULT_TAG] }),
                ...(hasUpgrade && { targets: [buildUpgradeRow(upgradeExecutor, hasImages, dockerfiles)] }),
            },
        },
        sources,
        listings,
        installed,
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '{nx.json,**/package.json,**/Dockerfile,**/Dockerfile.*}',
    options: Options,
    prepare: (_missed, _options, context): Prepared => ({
        lockfile: getLockFileName(detectPackageManager(context.workspaceRoot)),
        configSet: new Set(context.configFiles),
        dockerfilesByRoot: Array.groupBy(context.configFiles.filter(isDockerfile).toSorted(), posix.dirname),
    }),
    nodes: (file, options, context, prepared) => {
        if (file === 'nx.json') {
            const engine = buildEngineProject(context.workspaceRoot, context.relativize, context.isContained, options);
            return {
                ...(engine !== undefined && { projects: { [engine[0]]: engine[1] } }),
                sources: ['nx.json'],
                environment: ENGINE_ENV_VARS,
            };
        }
        const root = posix.dirname(file);
        if (!context.isProject(root)) {
            return context.unregistered(root, [escapeGlob(file)]);
        }
        const upgradeExecutor = context.executor('upgrade');
        if (posix.basename(file) === 'package.json') {
            return inspectPackageManifest(file, options, context.workspaceRoot, context.readJson, upgradeExecutor, prepared);
        }
        const manifestFile = posix.join(root, 'package.json');
        const sources = [escapeGlob(file)];
        if (prepared.configSet.has(manifestFile)) {
            return { sources, listings: [escapeGlob(manifestFile)] };
        }
        const listings = Array.dedupe([escapeGlob(manifestFile), ...dockerfileGlobs(root)]);
        const dockerfiles = prepared.dockerfilesByRoot[root] ?? [file];
        return dockerfiles[0] === file ? { projects: { [root]: { targets: [buildUpgradeRow(upgradeExecutor, false, dockerfiles)] } }, sources, listings } : { sources, listings };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
