import { posix } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type ProjectGraph, type Tree } from '@nx/devkit';
import { run } from '@rasm/nx/runtime';
import { updateLockFiles } from '@rasm/nx/versioning';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { VersionActions } from 'nx/release';
import plugin from '#/package.json' with { type: 'json' };
import { readReleases } from '#/registry';
import { MANIFEST, Manifest } from '#/workspace';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ workspace: Schema.String, registry: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (tree: Tree, file: string, root: string) {
    const text = yield* Effect.fromNullishOr(tree.read(file, 'utf-8'));
    const raw = yield* Effect.fromResult(Toml.parse(text));
    const { package: crate, workspace, target, ...tables } = yield* Schema.decodeEffect(Manifest)(raw);
    const rows = (scope: readonly string[], kinds: (typeof Manifest.fields.target.schema.value)['Type']) =>
        Struct.keys(Manifest.fields.target.schema.value.fields).flatMap((kind) =>
            Record.collect(kinds[kind] ?? {}, (key, row) =>
                Predicate.isString(row) || (row.path ?? row.workspace) === undefined ? [] : [{ file, text, raw, key, at: [...scope, kind], field: [...scope, kind, key, 'version'], current: row.version, inherited: row.workspace === true, root: posix.dirname(joinPathFragments(root, row.path ?? '', MANIFEST)) }],
            ).flat(),
        );
    return { file, text, raw, crate, shared: workspace?.package?.version, catalog: rows(['workspace'], workspace ?? {}), required: [...rows([], tables), ...Record.collect(target ?? {}, (platform, kinds) => rows(['target', platform], kinds)).flat()] };
});

const setField = (value: Record<string, unknown>, [key, ...rest]: readonly string[], next: unknown): Record<string, unknown> =>
    key === undefined ? value : { ...value, [key]: rest.length === 0 ? next : setField(Record.get(value, key).pipe(Option.filter(Predicate.isObject), Option.getOrElse(Record.empty)), rest, next) };

const patchManifests = (tree: Tree, edits: readonly { readonly file: string; readonly text: string; readonly raw: Readonly<Record<string, unknown>>; readonly field: readonly string[]; readonly value: string }[]) =>
    Record.collect(Array.groupBy(edits, Struct.get('file')), (file, group) => {
        const { text, raw } = Array.headNonEmpty(group);
        const value = group.reduce((held, edit) => setField(held, edit.field, edit.value), raw);
        tree.write(file, patch(text, value));
        return `Updated ${group.length} fields in ${file}`;
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

class CargoVersionActions extends VersionActions {
    override readonly validManifestFilenames = [MANIFEST];
    override readonly excludeManifestsFromFormatting = true;

    #read(tree: Tree, manifestPath = joinPathFragments(this.projectGraphNode.data.root, MANIFEST)) {
        return Effect.gen({ self: this }, function* () {
            const { workspace, registry } = yield* Schema.decodeUnknownEffect(Options)(this.finalConfigForProject.versionActionsOptions);
            const [own, shared] = yield* Effect.all([read(tree, manifestPath, this.projectGraphNode.data.root), read(tree, workspace, posix.dirname(workspace))]);
            const version = own.crate?.version ?? '0.0.0';
            return {
                registry,
                name: own.crate?.name,
                catalog: shared.catalog,
                version: Predicate.isString(version) ? { ...own, field: ['package', 'version'], current: version, inherited: false } : { ...shared, field: ['workspace', 'package', 'version'], current: shared.shared ?? '0.0.0', inherited: true },
                required: own.required.flatMap((row) => (row.inherited ? shared.catalog.filter(({ key }) => key === row.key).map((held) => ({ ...held, at: row.at })) : [row])),
            };
        });
    }

    override validate(tree: Tree) {
        const checked = Effect.forEach(
            this.manifestsToUpdate,
            ({ manifestPath }) =>
                Effect.flatMap(this.#read(tree, manifestPath), ({ version: { file, inherited } }) =>
                    inherited && this.releaseGroup['projectsRelationship'] === 'independent'
                        ? new Cause.UnknownError(manifestPath, `${manifestPath}: inherits the version in ${file}, which every inheriting member shares, so ${this.projectGraphNode.name} needs a fixed release group in place of the independent group ${this.releaseGroup.name}`)
                        : Effect.void,
                ),
            { discard: true },
        );
        return super.validate(tree).then(() => run(checked));
    }

    readCurrentVersionFromSourceManifest(tree: Tree) {
        return run(Effect.map(this.#read(tree), ({ version: { file, current } }) => ({ manifestPath: file, currentVersion: current })));
    }

    readCurrentVersionFromRegistry(tree: Tree) {
        return run(
            Effect.gen({ self: this }, function* () {
                const { name, registry } = yield* this.#read(tree);
                const releases = yield* readReleases(yield* Effect.fromNullishOr(name), { registry, cwd: tree.root });
                return Option.getOrNull(
                    Option.map(
                        Array.findFirst(releases, ({ yanked }) => !yanked),
                        ({ version }) => ({ currentVersion: SemVer.format(version), logText: `the sparse index of ${registry ?? 'crates.io'}` }),
                    ),
                );
            }),
        );
    }

    override readDependencies(tree: Tree, { nodes, dependencies }: ProjectGraph) {
        return run(Effect.map(this.#read(tree), ({ required }) => (dependencies[this.projectGraphNode.name] ?? []).filter(({ target }) => required.some(({ root }) => root === nodes[target]?.data.root))));
    }

    readCurrentVersionOfDependency(tree: Tree, { nodes }: ProjectGraph, dependencyProjectName: string) {
        return run(
            Effect.map(this.#read(tree), ({ required }) => {
                const found = required.find(({ root, current }) => current !== undefined && root === nodes[dependencyProjectName]?.data.root);
                return { currentVersion: found?.current ?? null, dependencyCollection: found?.at.join('.') ?? null };
            }),
        );
    }

    updateProjectVersion(tree: Tree, value: string) {
        const update = ({ manifestPath }: VersionActions['manifestsToUpdate'][number]) =>
            Effect.map(this.#read(tree, manifestPath), ({ version, catalog }) => {
                const own = catalog.filter(({ root, current }) => current !== undefined && root === this.projectGraphNode.data.root);
                patchManifests(
                    tree,
                    [version, ...own].map((row) => ({ ...row, value })),
                );
                return `New version ${value} written to ${version.file}`;
            });
        return run(Effect.forEach(this.manifestsToUpdate, update));
    }

    updateProjectDependencies(tree: Tree, { nodes }: ProjectGraph, dependenciesToUpdate: Record<string, string>) {
        return run(
            Effect.gen({ self: this }, function* () {
                const versions = new Map(Record.collect(dependenciesToUpdate, (project, value) => [nodes[project]?.data.root, value]));
                const manifests = yield* Effect.forEach(this.manifestsToUpdate, ({ manifestPath }) => this.#read(tree, manifestPath));
                const rows = manifests.flatMap(Struct.get('required')).filter(({ current }) => current !== undefined);
                return patchManifests(
                    tree,
                    rows.flatMap((row) => Array.fromNullishOr(versions.get(row.root)).map((value) => ({ ...row, value }))),
                );
            }),
        );
    }
}

const afterAllProjectsVersioned = updateLockFiles(`${plugin.name}/release/version-actions`, ['cargo', 'update', '--workspace']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default CargoVersionActions;
