import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { MSBuild } from '@rasm/nx-dotnet/msbuild';
import { Plugin } from '@rasm/nx/plugin';
import { Array, Effect, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Yak } from '#/yak';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_HOSTS = Struct.keys(Yak.platforms);
const YAK_ARCHIVES = `**/${Yak.archives}`;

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
        const evaluation = yield* MSBuild.evaluate(context);
        const dependsOn = [context.targetName('pack')];
        const describe = (node: (typeof evaluation.nodes)[number]) => {
            const { file, root, name, version, platforms, configurations, configurationPlatforms } = node;
            const released = version !== null;
            const outputPath = context.resolveOutput(options.outputPath, root, name).replaceAll('{version}', version ?? '');
            const source = options.source === undefined ? {} : { source: context.resolveOutput(options.source, root, name) };
            const hosts = YAK_HOSTS.filter((host) => platforms.length === 0 || platforms.includes(host));
            const closure = evaluation.runtimeProjects(node);
            const archives = evaluation.archives(hosts.includes('darwin') ? closure : []);
            const packs = Array.dedupe(
                closure
                    .filter((project) => hosts.some((host) => project.nativeRuntimes.includes(host)))
                    .flatMap(Struct.get('implicit'))
                    .filter(Struct.get('native'))
                    .map(Struct.get('name')),
            );
            const target = { dependsOn: [context.targetName('build')], inputs: [{ dependentTasksOutputFiles: '**/*' }], configurations: Record.map(configurations, () => ({})) };
            const pack = {
                verb: 'pack',
                technology: 'yak',
                release: released,
                platforms,
                configurations: configurationPlatforms,
                target: {
                    ...target,
                    dependsOn: [...target.dependsOn, ...(archives.projects.length > 0 ? [{ projects: archives.projects, target: context.targetName('archive') }] : [])],
                    executor: context.executor('pack'),
                    options: { ...source, outputPath, platform: Predicate.isTupleOf(hosts, 1) ? Yak.platforms[hosts[0]] : 'any', ...(archives.projects.length > 0 && { archives: archives.files }), outputs: [posix.join(escapeGlob(outputPath), Yak.archives)] },
                    metadata: { description: `Packs ${name} into Rhino Yak archives` },
                },
            };
            const hosted = { platforms: hosts, configurations: configurationPlatforms };
            const install = {
                ...hosted,
                verb: 'install',
                technology: pack.technology,
                target: { configurations: target.configurations, executor: context.executor('install'), dependsOn, inputs: [{ dependentTasksOutputFiles: YAK_ARCHIVES }], parallelism: false, metadata: { description: `Installs ${name} into Rhino through yak install` } },
            };
            const dev = { ...hosted, verb: 'dev', target: { ...target, executor: context.executor('dev'), options: source, metadata: { description: `Prepares ${name} publish directory for RHINO_PACKAGE_DIRS development loading` } } };
            const publish = {
                ...context.publish({
                    technology: pack.technology,
                    dependsOn,
                    files: [YAK_ARCHIVES],
                    options: { commands: [`YAK_TOKEN="$${options.yakCredential}" yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`], credentials: [options.yakCredential] },
                    description: `Publishes ${name} .yak archives to the Rhino Yak server`,
                }),
                platforms,
            };
            const project = {
                name,
                metadata: { technologies: ['rhino', pack.technology] },
                ...(released && { release: { version: { versionActionsOptions: { manifests: [posix.basename(file)], packs, ...(options.yakSource !== undefined && { source: options.yakSource }) } } } }),
                targets: [pack, ...(hosts.length > 0 ? [install, dev] : []), ...(released ? [publish] : [])],
            };
            return { projects: { [root]: project }, ...evaluation.stamp(node, file, { projects: closure }) };
        };
        return (file: string) => UndefinedOr.match(evaluation.byFile.get(file), { onUndefined: () => evaluation.refuse(file), onDefined: (node) => (node.publishable && Yak.isPlugIn(node.targetExt) ? describe(node) : evaluation.stamp(node, file)) });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
