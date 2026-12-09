import { join, posix, resolve } from 'node:path';
import { env } from 'node:process';
import { detectPackageManager, escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getLockFileName, readModulePackageJson } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Dependencies } from '@rasm/nx/workspace/dependencies';
import { paths } from '@rasm/nx/workspace/paths';
import { Array, Effect, Match, Option, Record, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        ...Dependencies.fields,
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

const engineTarget = ({ verb, command, description, help, continuous }: { readonly verb: 'serve' | 'upgrade'; readonly command: string; readonly description: string; readonly help: NonNullable<NonNullable<TargetConfiguration['metadata']>['help']>; readonly continuous: boolean }) => ({
    verb,
    ...(verb === 'upgrade' && { tool: 'colima' }),
    technology: 'docker',
    target: { executor: 'nx:run-commands', options: { command }, inputs: [], ...(continuous && { continuous, readyWhen: { logMatches: 'Docker Engine ready' } }), metadata: { description, help } } satisfies TargetConfiguration,
});

const leased = (held: string, start: string) =>
    [
        'if command -v flock > /dev/null 2>&1; then hold() { flock "$@"; }; try() { flock -n "$@"; }',
        'else hold() { lockf -k -s "$@"; }; try() { lockf -k -s -t 0 "$@"; }; fi',
        'reap() {',
        "    trap '' HUP INT",
        '    exec > "$COLIMA_HOME/reaper.log" 2>&1',
        '    while :; do',
        '        for lease in "$COLIMA_HOME"/leases/*; do [ -e "$lease" ] && hold "$lease" true; done',
        '        exec 9>> "$COLIMA_HOME/state.lock" && hold 9',
        '        held=',
        '        for lease in "$COLIMA_HOME"/leases/*; do if [ ! -e "$lease" ]; then :; elif try "$lease" true; then rm -f "$lease"; else held=1; fi; done',
        '        [ -z "$held" ] && break',
        '        exec 9>&-',
        '    done',
        `    docker ps --format '{{.Label "org.testcontainers"}}' | grep -qvx true || { ids=$(docker ps --all --quiet --filter label=org.testcontainers=true); [ -z "$ids" ] || docker rm --force --volumes $ids; docker network prune --force --filter label=org.testcontainers=true; colima stop; }`,
        '    exec 7>&- 9>&-',
        '}',
        'mkdir -p "$COLIMA_HOME/leases" && exec 9>> "$COLIMA_HOME/state.lock" && hold 9 && exec 8>> "$COLIMA_HOME/leases/$$" && hold 8 && exec 7>> "$COLIMA_HOME/reaper.lock" || exit',
        '! try 7 || ( exec 8>&- 9>&-; reap < /dev/null & )',
        'exec 7>&-',
        `( exec 7>&- 8>&- 9>&-; colima status > /dev/null 2>&1 || { ${start}; }; ) && exec 9>&- && docker version > /dev/null 8>&- && ${held}`,
    ].join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '{nx.json,**/package.json,**/Dockerfile,**/Dockerfile.*}',
    options: Schema.Struct({
        clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@pulumi/docker']))),
        memory: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        disk: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        tag: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('docker'))),
    }),
    nodes: (_missed, context) => {
        const lockfile = getLockFileName(detectPackageManager(context.workspaceRoot));
        const dockerfilesByRoot = Array.groupBy(context.configFiles.filter((file) => /^Dockerfile(?:\.|$)/u.test(posix.basename(file))).toSorted(), posix.dirname);
        return (file) =>
            Match.value(file).pipe(
                Match.when('nx.json', () => {
                    const flags = (['memory', 'disk'] as const).flatMap((flag) => Array.fromNullishOr(context.options[flag]).map((value) => `--${flag} ${value} `)).join('');
                    const start = (args: string) =>
                        `colima start --activate=false --ssh-config=false --mount none --port-forwarder grpc ${flags}--cpus "$(c=$(getconf _NPROCESSORS_ONLN); [ "$c" -gt 1 ] && echo $((c / 2)) || echo 1)"${args} && colima ssh -- sudo sh -c 'tune2fs -o discard "$(findmnt -nvo SOURCE -T /var/lib/docker)" && mount -o remount,discard /var/lib/docker'`;
                    const base = { name: 'docker', metadata: { technologies: ['docker'] } };
                    const colimaProject = {
                        ...base,
                        targets: [
                            engineTarget({
                                verb: 'serve',
                                command: leased(`printf '%s ready at %s\\n' 'Docker Engine' "$DOCKER_HOST" && exec tail -f /dev/null`, start(' {args}')),
                                description:
                                    'Holds a lease on the Colima VM while dependent tasks run, starting it on half the cores with /var/lib/docker mounted with discard where none runs, and leaves a reaper that removes testcontainers containers and networks and stops the VM once the last lease ends while no other container runs',
                                help: { command: 'colima start --help', example: { args: ['--verbose'] } },
                                continuous: true,
                            }),
                            engineTarget({
                                verb: 'upgrade',
                                command: leased('colima update 8>&-', start('')),
                                description: 'Updates the container runtime inside the Colima VM under a lease, with colima update',
                                help: { command: 'colima update --help', example: { args: [] } },
                                continuous: false,
                            }),
                        ],
                        clean: {
                            commands: [['sh', '-c', leased('docker image prune --all --force 8>&- && docker builder prune --force 8>&-', start(''))] as const],
                            configurations: { cache: { commands: [['colima', 'delete', '--data', '--force'] as const, ['colima', 'prune', '--all', '--force'] as const] } },
                            metadata: {
                                description: 'Removes images no container uses and dangling build cache under a lease, and under configuration cache deletes the VM with its data and every asset Colima downloaded',
                                help: { command: 'colima delete --help', example: { args: [] } },
                            },
                        },
                    };
                    const serviceProject = {
                        ...base,
                        targets: [
                            engineTarget({
                                verb: 'serve',
                                command: 'docker version',
                                description: 'Confirms the Docker Engine at DOCKER_HOST or the default socket answers, with docker version',
                                help: { command: 'docker version --help', example: { args: [] } },
                                continuous: false,
                            }),
                        ],
                    };
                    const engine = [...Option.toArray(readEnv('COLIMA_HOME')).map((at) => [at, colimaProject] as const), ...Option.toArray(readEnv('CACHE_DIR')).map((at) => [join(at, 'docker'), serviceProject] as const)]
                        .map(([at, project]) => [context.relativize(resolve(context.workspaceRoot, at)), project] as const)
                        .find(([root]) => paths.isContained(root) && root !== '.');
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
                    const names = Option.match(parsed, { onNone: Array.empty, onSome: (stated) => Dependencies.names(stated, ['dependencies', 'devDependencies']) });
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
                                                    inputs: [...(images ? [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }] : []), ...dockerfiles.map((dockerfile) => paths.fileset(dockerfile))],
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
