import { posix } from 'node:path';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Equal, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Images = Schema.Struct({ nx: Schema.Struct({ metadata: Schema.Struct({ docker: Schema.Struct({ images: Schema.Unknown }) }) }) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/{package.json,Dockerfile,Containerfile}',
    options: Schema.Struct({ clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@testcontainers/*', '@pulumi/docker']))) }),
    nodes: (_missed, context) => {
        const rootOf = (file: string) => NxWorkspace.normalizeRoot(posix.dirname(file));
        const dockerfiles = Array.groupBy(context.configFiles.filter((file) => posix.basename(file) !== 'package.json').toSorted(), rootOf);
        return (file) => {
            const root = rootOf(file);
            const manifest = posix.join(root, 'package.json');
            const folderDockerfiles = dockerfiles[root] ?? [];
            const pinned = Option.exists(context.readJson(manifest, Images), ({ nx }) => !Equal.equals(nx.metadata.docker.images, {}));
            const isClient = file === manifest && NxWorkspace.dependencyNames(context.readProjectSettings(root), ['dependencies', 'devDependencies', 'optionalDependencies']).some((name) => context.options.clients.some((client) => posix.matchesGlob(name, client)));
            const upgrade = context.upgrade({
                options: { commands: [{ executor: context.executor('upgrade'), options: { ...(pinned && { manifest }), dockerfiles: folderDockerfiles } }] },
                inputs: [...(pinned ? [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }] : []), ...folderDockerfiles.map((dockerfile) => NxWorkspace.fileset(dockerfile))],
                description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag',
                help: 'regctl tag ls --help',
            });
            const ownsUpgrade = file === (pinned ? manifest : folderDockerfiles[0]);
            return (isClient || ownsUpgrade) && context.isProject(root) ? { projects: { [root]: { ...(isClient && { metadata: { channels: ['containers'] as const } }), ...(ownsUpgrade && { targets: [upgrade] }) } } } : {};
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
