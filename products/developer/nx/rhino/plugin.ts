import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Effect, Predicate, Record, Schema, Struct } from 'effect';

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
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { options } = context;
        const { MSBuild } = yield* Effect.promise(() => import('@rasm/nx-dotnet/msbuild'));
        const { nodes, refuse, stamp } = yield* MSBuild.evaluate(context, missed);
        const packName = context.targetName('pack');
        const results = Record.fromIterableWith(nodes, ({ file, name, targetExt, publishable, version, platforms, imports, declared }) => {
            const root = posix.dirname(file);
            const released = version !== null;
            const outputPath = context.resolveOutput(options.outputPath, root, name).replaceAll('{version}', version ?? '');
            const source = options.source === undefined ? {} : { source: context.resolveOutput(options.source, root, name) };
            const hosts = YAK_HOSTS.filter((host) => platforms.length === 0 || platforms.includes(host));
            const target = {
                dependsOn: [context.targetName('build')],
                inputs: [{ dependentTasksOutputFiles: '**/manifest.yml' }],
                configurations: Record.fromIterableWith(declared, ({ configuration }) => [configuration.toLowerCase(), {}] as const),
            };
            const pack = {
                verb: 'pack',
                technology: 'yak',
                release: released,
                platforms,
                target: {
                    ...target,
                    executor: context.executor('pack'),
                    cache: false,
                    options: { ...source, outputPath, platform: Predicate.isTupleOf(hosts, 1) ? YAK_PLATFORMS[hosts[0]] : 'any', outputs: [posix.join(escapeGlob(outputPath), '[!.]*.yak')] },
                    metadata: { description: `Packs ${name} into a Rhino Yak archive` },
                },
            };
            const hosted = [
                {
                    verb: 'install',
                    technology: 'yak',
                    platforms: hosts,
                    target: { ...target, executor: context.executor('install'), options: { name }, dependsOn: [packName], inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }], parallelism: false, metadata: { description: `Installs ${name} into Rhino through yak install` } },
                },
                {
                    verb: 'dev',
                    technology: 'rhino',
                    platforms: hosts,
                    target: { ...target, executor: context.executor('dev'), options: source, parallelism: false, metadata: { description: `Prepares ${name} publish directory for RHINO_PACKAGE_DIRS development loading` } },
                },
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
                ...(released && { release: { version: { versionActionsOptions: { manifests: [posix.basename(file)], ...(options.yakSource !== undefined && { source: options.yakSource }) } } } }),
                targets: [pack, ...(hosts.length > 0 ? hosted : []), ...(released ? [publish] : [])],
            };
            return [file, { ...(publishable && YAK_EXTENSIONS.has(targetExt.toLowerCase()) && { projects: { [root]: project } }), ...stamp(root, { files: [file, ...imports] }) }] as const;
        });
        return (file: string) => results[file] ?? refuse(file);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
