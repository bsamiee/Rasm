import { join, posix, resolve } from 'node:path';
import { detectPackageManager, escapeGlob } from '@nx/devkit';
import { getLockFileName, readModulePackageJson } from '@nx/devkit/internal';
import { type CleanContribution, Plugin, type TargetRow } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Match, Option, Record, Schema, Struct } from 'effect';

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

const engineTarget = ({ verb, command, description, example = [], dependsOn }: { readonly verb: string; readonly command: readonly string[]; readonly description: string; readonly example?: readonly string[]; readonly dependsOn?: readonly string[] }): TargetRow => ({
    verb,
    technology: 'docker',
    target: { executor: 'nx:run-commands', options: { command }, inputs: [], ...(dependsOn !== undefined && { dependsOn: [...dependsOn] }), metadata: { description, help: Plugin.help(`${command.join(' ')} --help`, ...example) } },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '{nx.json,**/package.json,**/Dockerfile,**/Dockerfile.*}',
    options: Schema.Struct({
        clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))),
        tag: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('docker'))),
    }),
    nodes: (_missed, context) => {
        const lockfile = getLockFileName(detectPackageManager(context.workspaceRoot));
        const dockerfilesByRoot = Array.groupBy(context.configFiles.filter((file) => /^Dockerfile(?:\.|$)/u.test(posix.basename(file))).toSorted(), posix.dirname);
        const engine = Array.findFirst(
            [
                {
                    at: context.env('COLIMA_HOME'),
                    project: {
                        targets: [
                            engineTarget({ verb: 'serve', command: ['colima', 'start'], example: ['--verbose'], description: 'Starts the workspace Colima VM from its template, or leaves the running VM in place' }),
                            engineTarget({ verb: 'upgrade', command: ['colima', 'update'], dependsOn: [context.targetName('serve')], description: 'Updates the container runtime in the workspace Colima VM' }),
                        ],
                        clean: {
                            commands: [{ command: ['docker', 'system', 'prune', '--all', '--force'], when: ['colima', 'status'] }],
                            configurations: { cache: { commands: [['colima', 'delete', '--data', '--force'], ...Option.toArray(context.env('COLIMA_CACHE_HOME')).map(() => ['colima', 'prune', '--force'] as const)] } },
                            metadata: {
                                description: 'Prunes unused images, build cache, stopped containers, and networks of a running workspace VM, leaving a stopped VM untouched, or under the cache configuration deletes the workspace VM with its data and prunes the downloads COLIMA_CACHE_HOME names',
                                help: Plugin.help('colima delete --help'),
                            },
                        } satisfies CleanContribution,
                    },
                },
                {
                    at: Option.map(context.env('CACHE_DIR'), (at) => join(at, 'docker')),
                    project: { targets: [engineTarget({ verb: 'serve', command: ['docker', 'version'], description: 'Confirms the Docker Engine at DOCKER_HOST or the default socket answers, with docker version' })] },
                },
            ],
            ({ at, project }) =>
                at.pipe(
                    Option.map((held) => context.relativize(resolve(context.workspaceRoot, held))),
                    Option.filter((root) => NxWorkspace.isContained(root) && root !== '.'),
                    Option.map((root) => ({ [root]: { name: 'docker', metadata: { technologies: ['docker'] }, ...project } })),
                ),
        );
        return (file) =>
            Match.value(file).pipe(
                Match.when('nx.json', (at) => ({ projects: Option.getOrElse(engine, Record.empty), sources: [at], environment: ['COLIMA_HOME', 'COLIMA_CACHE_HOME', 'CACHE_DIR'] })),
                Match.when(
                    (at) => !context.isProject(posix.dirname(at)),
                    (at) => context.unregistered(posix.dirname(at), [escapeGlob(at)]),
                ),
                Match.orElse((at) => {
                    const root = posix.dirname(at);
                    const manifest = posix.join(root, 'package.json');
                    const parsed = at === manifest ? context.readJson(at, PackageManifest) : Option.none();
                    const names = Option.match(parsed, { onNone: Array.empty, onSome: (stated) => NxWorkspace.Dependencies.names(stated, ['dependencies', 'devDependencies']) });
                    const direct = Array.intersection(context.options.clients, names).length > 0;
                    const resolved = Option.isSome(engine) && !direct ? names.flatMap((name) => Option.toArray(Option.liftThrowable(readModulePackageJson)(name, [join(context.workspaceRoot, root)]))) : [];
                    const matched = resolved.filter(({ packageJson }) => Array.intersection(context.options.clients, Record.keys(packageJson.dependencies ?? {})).length > 0);
                    const unresolved = Option.isSome(engine) && !direct && resolved.length < names.length;
                    const tagged = Option.isSome(engine) && (direct || matched.length > 0);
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
                                            context.upgrade({
                                                options: { commands: [{ executor: context.executor('upgrade'), options: { ...(images && { manifest }), dockerfiles } }] },
                                                inputs: [...(images ? [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }] : []), ...dockerfiles.map((dockerfile) => NxWorkspace.fileset(dockerfile))],
                                                description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag',
                                                help: 'regctl tag ls --help',
                                            }),
                                        ],
                                    }),
                                },
                            },
                        }),
                        sources: [at, ...(at === manifest && unresolved ? [lockfile] : [])].map(escapeGlob),
                        listings: [posix.join(escapeGlob(root), '{package.json,Dockerfile,Dockerfile.*}')],
                        environment: at === manifest && names.length > 0 ? ['COLIMA_HOME', 'CACHE_DIR'] : [],
                        installed: Array.dedupe(resolved.map(Struct.get('path'))),
                    };
                }),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
