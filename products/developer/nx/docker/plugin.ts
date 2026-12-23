import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace, WorkspaceDependencies } from '@rasm/nx/workspace';
import { Array, Effect, Option, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const PackageManifest = Schema.Struct({ ...WorkspaceDependencies.fields, nx: Schema.optionalKey(Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ docker: Schema.optionalKey(Schema.Struct({ images: Schema.Record(Schema.String, Schema.String) })) })) })) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '{nx.json,**/Dockerfile,**/Containerfile}',
    options: Schema.Struct({ clients: Schema.NonEmptyString.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['testcontainers', '@testcontainers/*', '@pulumi/docker']))) }),
    nodes: (_missed, context) => {
        const dockerfiles = Array.groupBy(context.configFiles.filter((file) => file !== 'nx.json').toSorted(), (file) => NxWorkspace.normalizeRoot(posix.dirname(file)));
        const read = (root: string) => {
            const manifest = posix.join(root, 'package.json');
            const held = context.readJson(manifest, PackageManifest);
            return {
                root,
                manifest,
                engine: Option.exists(held, (stated) => WorkspaceDependencies.names(stated, ['dependencies', 'devDependencies', 'optionalDependencies']).some((name) => context.options.clients.some((client) => posix.matchesGlob(name, client)))),
                images: Option.exists(held, ({ nx }) => !Record.isEmptyRecord(nx?.metadata?.docker?.images ?? {})),
            };
        };
        const upgrade = (root: string, manifest?: string): Plugin['TargetRow'] =>
            context.upgrade({
                options: { commands: [{ executor: context.executor('upgrade'), options: { ...(manifest !== undefined && { manifest }), dockerfiles: dockerfiles[root] ?? [] } }] },
                inputs: [...(manifest === undefined ? [] : [{ json: '{projectRoot}/package.json', fields: ['nx.metadata.docker.images'] }]), ...(dockerfiles[root] ?? []).map((file) => NxWorkspace.fileset(file))],
                description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag',
                help: 'regctl tag ls --help',
            });
        const beside = (root: string) => posix.join(escapeGlob(root), '{Dockerfile,Containerfile}');
        return (file) => {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            const { manifest: owner, images: pinned } = read(root);
            const own = context.isProject(root) ? { ...(!pinned && file === dockerfiles[root]?.[0] && { projects: { [root]: { targets: [upgrade(root)] } } }), sources: [file, owner].map(escapeGlob), listings: [beside(root)] } : context.unregistered(root, [escapeGlob(file)]);
            return file === 'nx.json'
                ? Effect.map(context.glob(['**/package.json'], ['**/node_modules/**']), ([manifests = []]) => {
                      const members = manifests
                          .map((manifest) => NxWorkspace.normalizeRoot(posix.dirname(manifest)))
                          .filter(context.isProject)
                          .map(read);
                      return {
                          projects: Record.fromEntries(
                              members
                                  .filter(({ engine, images }) => engine || images)
                                  .map(({ root: at, manifest, engine, images }) => [at, { ...(engine && { metadata: { channels: ['containers'] satisfies Plugin['TargetRow']['channels'] } }), ...(images && { targets: [upgrade(at, manifest)] }) }] as const),
                          ),
                          sources: [file, ...members.map(({ manifest }) => manifest)].map(escapeGlob),
                          listings: ['**/package.json', ...members.filter(({ images }) => images).map(({ root: at }) => beside(at))],
                      };
                  })
                : own;
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
