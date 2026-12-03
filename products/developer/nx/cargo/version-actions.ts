import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type ProjectGraph, type Tree } from '@nx/devkit';
import { run } from '@rasm/nx/runtime';
import { relocked } from '@rasm/nx/versioning';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { VersionActions } from 'nx/release';
import plugin from '#/package.json' with { type: 'json' };
import { CRATES_IO, indexed } from '#/registry';
import { MANIFEST, Manifest } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type Parsed = Effect.Success<ReturnType<typeof read>>;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ workspace: Schema.String, registry: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (tree: Tree, file: string) {
    const text = yield* Effect.fromNullishOr(tree.read(file, 'utf-8'));
    const raw = yield* Effect.fromResult(Toml.parse(text));
    return { file, text, raw, manifest: yield* Schema.decodeEffect(Manifest)(raw) };
});

const versioned = Effect.fnUntraced(function* (tree: Tree, manifest: string, shared: string) {
    const own = yield* read(tree, manifest);
    const version = own.manifest.package?.version;
    const inherited = typeof version === 'object';
    const owner = inherited && shared !== manifest ? yield* read(tree, shared) : own;
    return { ...owner, name: own.manifest.package?.name, inherited, field: inherited ? ['workspace', 'package', 'version'] : ['package', 'version'], current: (inherited ? owner.manifest.workspace?.package?.version : version) ?? '0.0.0' };
});

const crated = (tree: Tree, projectGraph: ProjectGraph, project: string) =>
    Option.fromNullishOr(projectGraph.nodes[project]?.data.root).pipe(
        Option.map((root) => joinPathFragments(root, MANIFEST)),
        Option.filter((manifest) => tree.exists(manifest)),
        Option.match({ onNone: () => Effect.succeed(project), onSome: (manifest) => Effect.map(read(tree, manifest), (held) => held.manifest.package?.name ?? project) }),
    );

const assigned = (value: Record<string, unknown>, [key, ...rest]: readonly string[], next: unknown): Record<string, unknown> =>
    key === undefined ? value : { ...value, [key]: rest.length === 0 ? next : assigned(Record.get(value, key).pipe(Option.filter(Predicate.isObject), Option.getOrElse(Record.empty)), rest, next) };

const patched = (tree: Tree, edits: readonly { readonly file: string; readonly text: string; readonly raw: Readonly<Record<string, unknown>>; readonly field: readonly string[]; readonly value: string }[]) =>
    Record.collect(Array.groupBy(edits, Struct.get('file')), (file, group) => {
        const { text, raw } = Array.headNonEmpty(group);
        const value = group.reduce((held, edit) => assigned(held, edit.field, edit.value), raw);
        tree.write(file, patch(text, value));
        return `Updated ${group.length} fields in ${file}`;
    });

const located = (held: Parsed, at: readonly string[], rows: (typeof Manifest.Type)['dependencies'] = {}) =>
    Record.collect(rows, (key, row) => (Predicate.isString(row) ? { ...held, key, crate: key, at, field: [...at, key], current: row, inherited: false } : { ...held, key, crate: row.package ?? key, at, field: [...at, key, 'version'], current: row.version, inherited: row.workspace === true }));

const required = (held: Parsed) =>
    [{ at: [], kinds: held.manifest }, ...Record.collect(held.manifest.target ?? {}, (platform, kinds) => ({ at: ['target', platform], kinds }))].flatMap(({ at, kinds }) => Struct.keys(Manifest.fields.target.schema.value.fields).flatMap((kind) => located(held, [...at, kind], kinds[kind])));

const catalogued = (held: Parsed) => located(held, ['workspace', 'dependencies'], held.manifest.workspace?.dependencies);

const declared = Effect.fnUntraced(function* (tree: Tree, manifest: string, shared: string) {
    const own = yield* read(tree, manifest);
    const rows = required(own);
    const owners = rows.some(Struct.get('inherited')) ? catalogued(shared === manifest ? own : yield* read(tree, shared)) : [];
    return rows.flatMap((row) => (row.inherited ? owners.filter(({ key }) => key === row.key).map((owner) => ({ ...owner, at: row.at })) : [row]));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class CargoVersionActions extends VersionActions {
    override readonly validManifestFilenames = [MANIFEST];
    override readonly excludeManifestsFromFormatting = true;

    get stated() {
        const manifest = joinPathFragments(this.projectGraphNode.data.root, MANIFEST);
        return Effect.map(Schema.decodeUnknownEffect(Options)(this.finalConfigForProject.versionActionsOptions), ({ workspace, registry }) => ({ manifest, registry, shared: workspace }));
    }

    override validate(tree: Tree) {
        const checked = Effect.gen({ self: this }, function* () {
            const { shared } = yield* this.stated;
            yield* Effect.forEach(
                this.manifestsToUpdate,
                ({ manifestPath }) =>
                    Effect.flatMap(versioned(tree, manifestPath, shared), ({ file, inherited }) =>
                        inherited && this.releaseGroup['projectsRelationship'] === 'independent'
                            ? new Cause.UnknownError(manifestPath, `${manifestPath}: inherits the version in ${file}, which every inheriting member shares, so ${this.projectGraphNode.name} needs a fixed release group in place of the independent group ${this.releaseGroup.name}`)
                            : Effect.void,
                    ),
                { discard: true },
            );
        });
        return super.validate(tree).then(() => run(checked));
    }

    readCurrentVersionFromSourceManifest(tree: Tree) {
        return this.stated.pipe(
            Effect.flatMap(({ manifest, shared }) => versioned(tree, manifest, shared)),
            Effect.map(({ file, current }) => ({ manifestPath: file, currentVersion: current })),
            run,
        );
    }

    readCurrentVersionFromRegistry(tree: Tree) {
        return run(
            Effect.gen({ self: this }, function* () {
                const { manifest, registry = CRATES_IO.name } = yield* this.stated;
                const { manifest: held } = yield* read(tree, manifest);
                const crate = yield* Effect.mapError(Effect.fromNullishOr(held.package?.name), () => new Cause.NoSuchElementError(`${manifest} states no package`));
                const newest = Array.findFirst(yield* indexed(crate, { registry, cwd: tree.root }), ({ yanked }) => !yanked);
                return Option.getOrNull(Option.map(newest, ({ version }) => ({ currentVersion: SemVer.format(version), logText: `the ${registry} index` })));
            }),
        );
    }

    override readDependencies(tree: Tree, projectGraph: ProjectGraph) {
        return run(
            Effect.gen({ self: this }, function* () {
                const { manifest, shared } = yield* this.stated;
                const crates = new Set((yield* declared(tree, manifest, shared)).map(Struct.get('crate')));
                return yield* Effect.filter(projectGraph.dependencies[this.projectGraphNode.name] ?? [], ({ target }) => Effect.map(crated(tree, projectGraph, target), (crate) => crates.has(crate)));
            }),
        );
    }

    readCurrentVersionOfDependency(tree: Tree, projectGraph: ProjectGraph, dependencyProjectName: string) {
        return run(
            Effect.gen({ self: this }, function* () {
                const { manifest, shared } = yield* this.stated;
                const crate = yield* crated(tree, projectGraph, dependencyProjectName);
                const found = Array.findFirst(yield* declared(tree, manifest, shared), (row) => Option.filter(Option.fromUndefinedOr(row.current), () => row.crate === crate).pipe(Option.map((currentVersion) => ({ currentVersion, dependencyCollection: row.at.join('.') }))));
                return Option.getOrElse(found, () => ({ currentVersion: null, dependencyCollection: null }));
            }),
        );
    }

    updateProjectVersion(tree: Tree, newVersion: string) {
        const manifests = this.manifestsToUpdate;
        return run(
            Effect.flatMap(this.stated, ({ shared }) =>
                Effect.forEach(
                    manifests,
                    Effect.fnUntraced(function* ({ manifestPath }) {
                        const owner = yield* versioned(tree, manifestPath, shared);
                        const held = owner.file === shared ? owner : yield* read(tree, shared);
                        const rows = catalogued(held).filter(({ crate, current }) => crate === owner.name && current !== undefined);
                        patched(tree, [{ ...owner, value: newVersion }, ...rows.map((row) => ({ ...row, value: newVersion }))]);
                        return `New version ${newVersion} written to ${owner.file}`;
                    }),
                ),
            ),
        );
    }

    updateProjectDependencies(tree: Tree, projectGraph: ProjectGraph, dependenciesToUpdate: Record<string, string>) {
        return run(
            Effect.gen({ self: this }, function* () {
                const versions = new Map(yield* Effect.forEach(Record.toEntries(dependenciesToUpdate), ([project, version]) => Effect.map(crated(tree, projectGraph, project), (crate) => [crate, version] as const)));
                const { shared } = yield* this.stated;
                const rows = yield* Effect.forEach(this.manifestsToUpdate, ({ manifestPath }) => declared(tree, manifestPath, shared));
                const edits = Array.getSomes(rows.flat().map(({ crate, current, ...row }) => Option.map(Option.all([Option.fromUndefinedOr(current), Option.fromUndefinedOr(versions.get(crate))]), ([, value]) => ({ ...row, value }))));
                return patched(tree, edits);
            }),
        );
    }
}

const afterAllProjectsVersioned = relocked(`${plugin.name}/release/version-actions`, ['cargo', 'update', '--workspace']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default CargoVersionActions;
