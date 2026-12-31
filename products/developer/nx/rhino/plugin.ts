import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { MSBuild } from '@rasm/nx-dotnet/msbuild';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { Array, Effect, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const YAK_PLATFORMS = { darwin: 'mac', win32: 'win' } as const;
const YAK_HOSTS = Struct.keys(YAK_PLATFORMS);

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Plugin.outputPath, ...Struct.Record(['source', 'yakSource'], Schema.optionalKey(Schema.NonEmptyString)), yakCredential: Schema.NonEmptyString.check(Schema.isPattern(/^[A-Z_a-z]\w*$/v)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('YAK_TOKEN'))) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: MSBuild.projects,
    options: Options,
    technology: 'rhino',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options } = context;
        const { nodes, refuse, stamp } = yield* MSBuild.evaluate(context);
        const packName = context.targetName('pack');
        const projects = new Map(nodes.map((node) => [node.root, node] as const));
        const byFile = new Map(nodes.map((node) => [node.file, node] as const));
        const describe = (node: (typeof nodes)[number]) => {
            const { file, root, name, version, platforms, configurations, configurationPlatforms } = node;
            const released = version !== null;
            const outputPath = context.resolveOutput(options.outputPath, root, name).replaceAll('{version}', version ?? '');
            const source = options.source === undefined ? {} : { source: context.resolveOutput(options.source, root, name) };
            const hosts = YAK_HOSTS.filter((host) => platforms.length === 0 || platforms.includes(host));
            const closure = Traversal.from([node], (project) => project.references.filter(({ linked, copied }) => linked && copied).flatMap((reference) => Array.fromNullishOr(projects.get(reference.root))));
            const libraries = (systems: typeof hosts) => Array.dedupe(closure.filter((project) => systems.some((system) => project.nativeRuntimes.includes(system))).flatMap((project) => project.implicit.map(Struct.get('name'))));
            const archives = hosts.includes('darwin') ? Array.dedupe(closure.flatMap((project) => project.nativeAssets.filter(({ archive }) => archive !== '').map(Struct.get('project')))) : [];
            const target = { dependsOn: [context.targetName('build')], inputs: [{ dependentTasksOutputFiles: '**/*' }], configurations: Record.map(configurations, () => ({})) };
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
            return { projects: { [root]: project }, ...stamp(node, file, { files: closure.flatMap((member) => [member.file, ...member.imports]) }) };
        };
        return (file: string) => UndefinedOr.match(byFile.get(file), { onUndefined: () => refuse(file), onDefined: (node) => (node.publishable && YAK_EXTENSIONS.has(node.targetExt.toLowerCase()) ? describe(node) : stamp(node, file)) });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
