import { posix, relative, resolve } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { DependencyType, joinPathFragments, normalizePath, type ProjectGraph, type ProjectGraphDependency, type Tree } from '@nx/devkit';
import { relocked, texted } from '@rasm/nx/release';
import { run, toml } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Equivalence, Option, Record, Schema, SemVer, Struct } from 'effect';
import { VersionActions } from 'nx/release';
import { CRATES_IO, indexed, listed } from '#/registry';
import { ACTIONS, DependencyTables, MANIFEST, Table } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type ManifestReading = Effect.Success<ReturnType<typeof read>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const IMPLICIT: ProjectGraphDependency['type'] = DependencyType.implicit;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ workspace: Schema.String, lock: Schema.String, registry: Schema.optionalKey(Schema.String) });
const Specifier = Schema.Struct({ version: Schema.optionalKey(Schema.String), package: Schema.optionalKey(Schema.String), path: Schema.optionalKey(Schema.String), workspace: Schema.optionalKey(Schema.Boolean) });
const Requirement = Schema.Union([Schema.String, Specifier]);
const Dependencies = Schema.Record(Schema.String, Requirement);
const Manifest = Schema.Struct({
    package: Schema.optionalKey(Schema.Struct({ name: Schema.String, version: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ workspace: Schema.Literal(true) })])) })),
    workspace: Schema.optionalKey(Schema.Struct({ package: Schema.optionalKey(Schema.Struct({ version: Schema.optionalKey(Schema.String) })) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const table = (value: unknown): Readonly<Record<string, unknown>> => Option.getOrElse(Schema.decodeUnknownOption(Table)(value), Record.empty);

const read = Effect.fnUntraced(function* (tree: Tree, file: string) {
    const text = yield* texted(tree, file);
    const raw = table(yield* toml(text, file));
    return { file, text, raw, manifest: yield* Schema.decodeEffect(Manifest)(raw) };
});

const versioned = Effect.fnUntraced(function* (tree: Tree, manifest: string, shared: string) {
    const own = yield* read(tree, manifest);
    const version = own.manifest.package?.version;
    const inherited = typeof version === 'object';
    const owner = inherited && shared !== manifest ? yield* read(tree, shared) : own;
    return { ...owner, name: own.manifest.package?.name, inherited, field: inherited ? ['workspace', 'package', 'version'] : ['package', 'version'], current: (inherited ? owner.manifest.workspace?.package?.version : version) ?? '0.0.0' };
});

const crated = (tree: Tree, projectGraph: ProjectGraph, project: string) => {
    const root = projectGraph.nodes[project]?.data.root;
    const manifest = root === undefined ? undefined : joinPathFragments(root, MANIFEST);
    return manifest !== undefined && tree.exists(manifest) ? Effect.map(read(tree, manifest), (held) => held.manifest.package?.name ?? project) : Effect.succeed(project);
};

const assigned = (value: Record<string, unknown>, [key, ...rest]: readonly string[], next: unknown): Record<string, unknown> => (key === undefined ? value : { ...value, [key]: rest.length === 0 ? next : assigned(table(value[key]), rest, next) });

const patched = (tree: Tree, edits: readonly { readonly file: string; readonly text: string; readonly raw: Readonly<Record<string, unknown>>; readonly field: readonly string[]; readonly value: string }[]) =>
    Record.collect(Array.groupBy(edits, Struct.get('file')), (file, group) => {
        const { text, raw } = Array.headNonEmpty(group);
        const sameField = Array.makeEquivalence(Equivalence.String);
        const fields = Array.dedupeWith(group, (left, right) => sameField(left.field, right.field));
        const value = fields.reduce((held, edit) => assigned(held, edit.field, edit.value), raw);
        tree.write(file, patch(text, value));
        return `Updated ${fields.length} fields in ${file}`;
    });

const requirements = (manifest: ManifestReading, collections: readonly (readonly string[])[]) =>
    collections.flatMap((at) =>
        Record.collect(Option.getOrElse(Schema.decodeUnknownOption(Dependencies)(at.reduce<unknown>((value, key) => table(value)[key], manifest.raw)), Record.empty), (key, requirement) => {
            const specifier: typeof Specifier.Type = typeof requirement === 'string' ? { version: requirement } : requirement;
            const { package: crate = key, version: current, workspace: inherited = false, path } = specifier;
            const field = typeof requirement === 'string' ? [...at, key] : [...at, key, 'version'];
            return { ...manifest, key, crate, field, collection: at.join('.'), current, inherited, path };
        }),
    );

const sharedRequirements = (manifest: ManifestReading) => requirements(manifest, [['workspace', 'dependencies']]);

const resolvedRequirements = Effect.fnUntraced(function* (tree: Tree, manifest: ManifestReading, shared: string) {
    const tables = Record.keys(DependencyTables.fields);
    const declared = requirements(manifest, [...tables.map((kind) => [kind]), ...Array.cartesianWith(Record.keys(table(manifest.raw['target'])), tables, (platform, kind) => ['target', platform, kind])]);
    if (!declared.some(({ inherited }) => inherited)) {
        return declared;
    }
    const workspace = shared === manifest.file ? manifest : yield* read(tree, shared);
    const aliases = new Map(sharedRequirements(workspace).map((row) => [row.key, row] as const));
    return declared.flatMap((row) => (row.inherited ? Array.fromNullishOr(aliases.get(row.key)).map((owner) => ({ ...owner, inherited: true, collection: row.collection })) : [row]));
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
                const newest = listed(yield* indexed(crate, { registry, cwd: tree.root }));
                return Option.getOrNull(Option.map(newest, (version) => ({ currentVersion: SemVer.format(version), logText: `the ${registry} index` })));
            }),
        );
    }

    override readDependencies(tree: Tree, projectGraph: ProjectGraph) {
        return run(
            Effect.gen({ self: this }, function* () {
                const edges = projectGraph.dependencies[this.projectGraphNode.name] ?? [];
                if (!edges.some(({ type }) => type === IMPLICIT)) {
                    return edges;
                }
                const { manifest, shared } = yield* this.stated;
                const declared = yield* resolvedRequirements(tree, yield* read(tree, manifest), shared);
                const inheritedRoots = new Set(declared.flatMap(({ inherited, file, path }) => (inherited && path !== undefined ? [normalizePath(relative(tree.root, resolve(tree.root, posix.dirname(file), path))) || '.'] : [])));
                return edges.filter(({ type, target }) => type !== IMPLICIT || inheritedRoots.has(projectGraph.nodes[target]?.data.root ?? ''));
            }),
        );
    }

    readCurrentVersionOfDependency(tree: Tree, projectGraph: ProjectGraph, dependencyProjectName: string) {
        return run(
            Effect.gen({ self: this }, function* () {
                const { manifest, shared } = yield* this.stated;
                const crate = yield* crated(tree, projectGraph, dependencyProjectName);
                const rows = yield* resolvedRequirements(tree, yield* read(tree, manifest), shared);
                return Option.getOrElse(
                    Array.findFirst(rows, ({ crate: name, current, collection }) => (name === crate ? Option.map(Option.fromUndefinedOr(current), (currentVersion) => ({ currentVersion, dependencyCollection: collection })) : Option.none())),
                    () => ({ currentVersion: null, dependencyCollection: null }),
                );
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
                        const rows = sharedRequirements(held).filter(({ crate, current }) => crate === owner.name && current !== undefined);
                        patched(tree, [{ ...owner, value: newVersion }, ...rows.map(({ field }) => ({ ...held, field, value: newVersion }))]);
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
                const rows = yield* Effect.map(
                    Effect.forEach(
                        this.manifestsToUpdate,
                        Effect.fnUntraced(function* ({ manifestPath }) {
                            return yield* resolvedRequirements(tree, yield* read(tree, manifestPath), shared);
                        }),
                    ),
                    Array.flatten,
                );
                const edits = Array.getSomes(rows.map(({ crate, current, ...row }) => Option.map(Option.all([Option.fromUndefinedOr(current), Option.fromUndefinedOr(versions.get(crate))]), ([, value]) => ({ ...row, value }))));
                return patched(tree, edits);
            }),
        );
    }
}

const afterAllProjectsVersioned = relocked(ACTIONS, ['cargo', 'update', '--workspace']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default CargoVersionActions;
