import { join, posix, resolve } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import { detectPackageManager, escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getLockFileName, readModulePackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Match, Option, Record, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        ...NxWorkspace.Dependencies.fields,
        nx: Schema.optionalKey(
            Schema.Struct({
                metadata: Schema.optionalKey(
                    Schema.Struct({
                        docker: Schema.optionalKey(Schema.Struct({ images: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) })),
                    }),
                ),
            }),
        ),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readEnv = (name: string) => Option.fromNullishOr(env[name]).pipe(Option.filter(String.isNonEmpty));

const engineTarget = ({
    verb,
    command,
    description,
    help,
    readyWhen,
}: {
    readonly verb: 'serve' | 'upgrade';
    readonly command: readonly string[];
    readonly description: string;
    readonly help: NonNullable<NonNullable<TargetConfiguration['metadata']>['help']>;
    readonly readyWhen?: NonNullable<TargetConfiguration['readyWhen']>;
}) => ({
    verb,
    ...(verb === 'upgrade' && { tool: 'colima' }),
    technology: 'docker',
    target: { executor: 'nx:run-commands', options: { command }, inputs: [], ...(readyWhen && { continuous: true, readyWhen }), metadata: { description, help } } satisfies TargetConfiguration,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '{nx.json,**/package.json,**/Dockerfile,**/Dockerfile.*}',
    options: Schema.Struct({
        clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))),
        memory: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
        disk: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        tag: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('docker'))),
    }),
    nodes: (_missed, context) => {
        const lockfile = getLockFileName(detectPackageManager(context.workspaceRoot));
        const dockerfilesByRoot = Array.groupBy(context.configFiles.filter((file) => /^Dockerfile(?:\.|$)/u.test(posix.basename(file))).toSorted(), posix.dirname);
        return (file) =>
            Match.value(file).pipe(
                Match.when('nx.json', () => {
                    const script = fileURLToPath(import.meta.resolve('@rasm/nx-docker/colima.bash'));
                    const resources = (['memory', 'disk'] as const).flatMap((flag) => Array.fromNullishOr(context.options[flag]).map((value) => `--${flag}=${value}`));
                    const colima = (action: 'serve' | 'upgrade' | 'clean' | 'reset') => ['bash', script, action, ...(action === 'reset' ? [] : resources)] as const;
                    const base = { name: 'docker', metadata: { technologies: ['docker'] } };
                    const colimaProject = {
                        ...base,
                        targets: [
                            engineTarget({
                                verb: 'serve',
                                command: colima('serve'),
                                description: 'Shares the workspace Colima VM across Nx runs and releases it after the last dependent task',
                                help: { command: 'colima start --help', example: { args: ['--verbose'] } },
                                readyWhen: { logMatches: 'Docker Engine ready' },
                            }),
                            engineTarget({
                                verb: 'upgrade',
                                command: colima('upgrade'),
                                description: 'Updates the container runtime in the idle workspace Colima VM',
                                help: { command: 'colima update --help', example: { args: [] } },
                            }),
                        ],
                        clean: {
                            commands: [{ command: colima('clean'), forwardAllArgs: false }],
                            configurations: { cache: { commands: [{ command: colima('reset'), forwardAllArgs: false }] } },
                            metadata: {
                                description: 'Prunes unused images and build cache, or deletes the idle workspace VM and its data under the cache configuration',
                                help: { command: 'colima delete --help', example: { args: [] } },
                            },
                        },
                    };
                    const serviceProject = {
                        ...base,
                        targets: [
                            engineTarget({
                                verb: 'serve',
                                command: ['docker', 'version'],
                                description: 'Confirms the Docker Engine at DOCKER_HOST or the default socket answers, with docker version',
                                help: { command: 'docker version --help', example: { args: [] } },
                            }),
                        ],
                    };
                    const engine = [...Option.toArray(readEnv('COLIMA_HOME')).map((at) => [at, colimaProject] as const), ...Option.toArray(readEnv('CACHE_DIR')).map((at) => [join(at, 'docker'), serviceProject] as const)]
                        .map(([at, project]) => [context.relativize(resolve(context.workspaceRoot, at)), project] as const)
                        .find(([root]) => NxWorkspace.isContained(root) && root !== '.');
                    return { ...(engine !== undefined && { projects: { [engine[0]]: engine[1] } }), sources: ['nx.json'], environment: ['COLIMA_HOME', 'CACHE_DIR'] };
                }),
                Match.when(
                    (at) => !context.isProject(posix.dirname(at)),
                    (at) => context.unregistered(posix.dirname(at), [escapeGlob(at)]),
                ),
                Match.orElse((at) => {
                    const root = posix.dirname(at);
                    const manifest = posix.join(root, 'package.json');
                    const parsed = at === manifest ? context.readJson(at, PackageManifest) : Option.none();
                    const names = Option.match(parsed, { onNone: Array.empty, onSome: (stated) => NxWorkspace.Dependencies.names(stated, ['dependencies', 'devDependencies']) });
                    const directTagged = Array.intersection(context.options.clients, names).length > 0;
                    const resolved = !directTagged && names.length > 0 ? names.flatMap((name) => Option.toArray(Option.liftThrowable(readModulePackageJson)(name, [join(context.workspaceRoot, root)]))) : [];
                    const matched = resolved.filter(({ packageJson }) => Array.intersection(context.options.clients, Record.keys(packageJson.dependencies ?? {})).length > 0);
                    const tagged = directTagged || matched.length > 0;
                    const dockerfiles = dockerfilesByRoot[root] ?? [];
                    const images = Option.exists(parsed, (stated) => !Record.isEmptyRecord(stated.nx?.metadata?.docker?.images ?? {}));
                    const upgraded = (images || dockerfiles.length > 0) && at === (context.configFiles.includes(manifest) ? manifest : dockerfiles[0]);
                    return {
                        ...((tagged || upgraded) && {
                            projects: {
                                [root]: {
                                    ...(tagged && { tags: [context.options.tag] }),
                                    ...(upgraded && {
                                        targets: [
                                            {
                                                verb: 'upgrade',
                                                tool: 'docker',
                                                target: {
                                                    executor: context.executor('upgrade'),
                                                    options: { ...(images && { manifest }), dockerfiles },
                                                    inputs: [...(images ? [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }] : []), ...dockerfiles.map((dockerfile) => NxWorkspace.fileset(dockerfile))],
                                                    metadata: {
                                                        description: 'Upgrades image tag pins in nx.metadata.docker.images and Dockerfile FROM instructions via regctl',
                                                        help: { command: 'regctl tag ls --help', example: { options: { dryRun: true } } },
                                                    },
                                                },
                                            },
                                        ],
                                    }),
                                },
                            },
                        }),
                        sources: [at, ...(at === manifest && names.length > 0 ? [lockfile] : [])].map(escapeGlob),
                        listings: [posix.join(escapeGlob(root), '{package.json,Dockerfile,Dockerfile.*}')],
                        installed: Array.dedupe(matched.map(Struct.get('path'))),
                    };
                }),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
