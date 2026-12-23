import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Effect, Option, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const PackageManifest = Schema.Struct({ ...WorkspaceDependencies.fields, nx: Schema.optionalKey(Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ docker: Schema.optionalKey(Schema.Struct({ images: Schema.Record(Schema.String, Schema.String) })) })) })) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/{package.json,Dockerfile,Containerfile}',
    options: Schema.Struct({ clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@testcontainers/*', '@pulumi/docker']))) }),
    nodes: (_missed, context) => {
        const dockerfiles = Array.groupBy(context.configFiles.filter((file) => posix.basename(file) !== 'package.json').toSorted(), (file) => NxWorkspace.normalizeRoot(posix.dirname(file)));
        return (file) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            const manifest = posix.join(root, 'package.json');
            const held = context.readJson(manifest, PackageManifest);
            const beside = dockerfiles[root] ?? [];
            const pinned = Option.exists(held, ({ nx }) => !Record.isEmptyRecord(nx?.metadata?.docker?.images ?? {}));
            const engine = file === manifest && Option.exists(held, (stated) => WorkspaceDependencies.names(stated, ['dependencies', 'devDependencies', 'optionalDependencies']).some((name) => context.options.clients.some((client) => posix.matchesGlob(name, client))));
            const upgrade = context.upgrade({
                options: { commands: [{ executor: context.executor('upgrade'), options: { ...(pinned && { manifest }), dockerfiles: beside } }] },
                inputs: [...(pinned ? [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }] : []), ...beside.map((at) => NxWorkspace.fileset(at))],
                description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag',
                help: 'regctl tag ls --help',
            });
            const project = { ...(engine && { metadata: { channels: ['containers'] satisfies Plugin['TargetRow']['channels'] } }), ...(file === (pinned ? manifest : beside[0]) && { targets: [upgrade] }) };
            return context.isProject(root) ? { ...(Struct.keys(project).length > 0 && { projects: { [root]: project } }), sources: [file, manifest].map(escapeGlob), listings: [posix.join(escapeGlob(root), '{Dockerfile,Containerfile}')] } : context.unregistered(root, [escapeGlob(file)]);
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
