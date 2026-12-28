import { posix } from 'node:path';
import { platform } from 'node:process';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { Array, Effect, Predicate, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const YAK_PLATFORMS = { darwin: 'mac', win32: 'win' } as const;
const YAK_HOSTS = Struct.keys(YAK_PLATFORMS);

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Plugin.outputPath, ...Struct.Record(['source', 'yakSource'], Schema.optionalKey(Schema.NonEmptyString)), yakCredential: Schema.NonEmptyString.check(Schema.isPattern(/^[A-Z_a-z]\w*$/v)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('YAK_TOKEN'))) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/*{.csproj,.fsproj,.vbproj}',
    options: Options,
    technology: 'rhino',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options } = context;
        const { MSBuild } = yield* Effect.promise(() => import('@rasm/nx-dotnet/msbuild'));
        const { nodes, refuse, stamp } = yield* MSBuild.evaluate(context);
        const packName = context.targetName('pack');
        const projects = new Map(nodes.map((node) => [posix.dirname(node.file), node] as const));
        const results = Record.fromIterableWith(nodes, (node) => {
            const { file, name, targetExt, publishable, version, platforms, declared, configurationPlatforms } = node;
            const root = posix.dirname(file);
            const released = version !== null;
            const outputPath = context.resolveOutput(options.outputPath, root, name).replaceAll('{version}', version ?? '');
            const source = options.source === undefined ? {} : { source: context.resolveOutput(options.source, root, name) };
            const hosts = YAK_HOSTS.filter((host) => platforms.length === 0 || platforms.includes(host));
            const closure = publishable && YAK_EXTENSIONS.has(targetExt.toLowerCase()) ? Traversal.from([node], (project) => project.references.filter(({ linked, copied }) => linked && copied).flatMap((reference) => Array.fromNullishOr(projects.get(reference.root)))) : [];
            const libraries = (systems: typeof hosts) => Array.dedupe(closure.filter((project) => systems.some((system) => project.nativeRuntimes.includes(system))).flatMap((project) => project.implicit.map(Struct.get('name'))));
            const archives = platform === 'darwin' && hosts.includes('darwin') ? libraries(['darwin']) : [];
            const target = { dependsOn: [context.targetName('build')], inputs: [{ dependentTasksOutputFiles: '**/*' }], configurations: Record.fromIterableWith(declared, ({ configuration }) => [configuration.toLowerCase(), {}] as const) };
            const pack = {
                verb: 'pack',
                technology: 'yak',
                release: released,
                platforms,
                configurations: configurationPlatforms,
                target: {
                    ...target,
                    dependsOn: [...target.dependsOn, ...(archives.length > 0 ? [{ projects: archives, target: context.targetName('archive') }] : [])],
                    executor: context.executor('pack'),
                    options: { ...source, outputPath, platform: Predicate.isTupleOf(hosts, 1) ? YAK_PLATFORMS[hosts[0]] : 'any', outputs: [posix.join(escapeGlob(outputPath), '[!.]*.yak')] },
                    metadata: { description: `Packs ${name} into Rhino Yak archives` },
                },
            };
            const rhinoTargets = [
                {
                    verb: 'install',
                    technology: 'yak',
                    platforms: hosts,
                    configurations: configurationPlatforms,
                    target: { ...target, executor: context.executor('install'), dependsOn: [packName], inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }], parallelism: false, metadata: { description: `Installs ${name} into Rhino through yak install` } },
                },
                { verb: 'dev', platforms: hosts, configurations: configurationPlatforms, target: { ...target, executor: context.executor('dev'), options: source, metadata: { description: `Prepares ${name} publish directory for RHINO_PACKAGE_DIRS development loading` } } },
            ];
            const publish = {
                ...context.publish({
                    technology: 'yak',
                    dependsOn: [packName],
                    files: ['**/[!.]*.yak'],
                    options: { commands: [`YAK_TOKEN="$${options.yakCredential}" yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`], credentials: [options.yakCredential] },
                    description: `Publishes ${name} .yak archives to the Rhino Yak server`,
                }),
                platforms,
            };
            const project = {
                name,
                metadata: { technologies: ['rhino', 'yak'] },
                ...(released && { release: { version: { versionActionsOptions: { manifests: [posix.basename(file)], packs: libraries(hosts), ...(options.yakSource !== undefined && { source: options.yakSource }) } } } }),
                targets: [pack, ...(hosts.length > 0 ? rhinoTargets : []), ...(released ? [publish] : [])],
            };
            return [file, { ...(closure.length > 0 && { projects: { [root]: project } }), ...stamp(node, file, { files: closure.flatMap((member) => [member.file, ...member.imports]) }) }] as const;
        });
        return (file: string) => results[file] ?? refuse(file);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
