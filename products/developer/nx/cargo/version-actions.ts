import { posix } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type Tree } from '@nx/devkit';
import { versionActions } from '@rasm/nx/versioning';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import type { VersionActions } from 'nx/release';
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

const patchManifests = (edits: readonly { readonly file: string; readonly text: string; readonly raw: Readonly<Record<string, unknown>>; readonly field: readonly string[]; readonly value: string }[]) =>
    Record.map(Array.groupBy(edits, Struct.get('file')), (group) => {
        const { text, raw } = Array.headNonEmpty(group);
        return patch(
            text,
            group.reduce((held, edit) => setField(held, edit.field, edit.value), raw),
        );
    });

const readCrate = Effect.fnUntraced(function* (actions: VersionActions, tree: Tree, file: string) {
    const { root } = actions.projectGraphNode.data;
    const { workspace, registry } = yield* Schema.decodeUnknownEffect(Options)(actions.finalConfigForProject.versionActionsOptions);
    const [own, shared] = yield* Effect.all([read(tree, file, root), read(tree, workspace, posix.dirname(workspace))]);
    const version = own.crate?.version ?? '0.0.0';
    return {
        registry,
        name: own.crate?.name,
        catalog: shared.catalog.filter((row) => row.current !== undefined && row.root === root),
        version: Predicate.isString(version) ? { ...own, field: ['package', 'version'], current: version, inherited: false } : { ...shared, field: ['workspace', 'package', 'version'], current: shared.shared ?? '0.0.0', inherited: true },
        required: own.required.flatMap((row) => (row.inherited ? shared.catalog.filter(({ key }) => key === row.key).map((held) => ({ ...held, at: row.at })) : [row])),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const CargoVersionActions = versionActions(import.meta.url, {
    manifest: MANIFEST,
    lock: ['cargo', 'update', '--workspace'],
    validate: ({ actions, tree, file }) =>
        Effect.flatMap(readCrate(actions, tree, file), ({ version }) =>
            version.inherited && actions.releaseGroup['projectsRelationship'] === 'independent'
                ? new Cause.UnknownError(file, `${file}: inherits the version in ${version.file}, which every inheriting member shares, so ${actions.projectGraphNode.name} needs a fixed release group in place of the independent group ${actions.releaseGroup.name}`)
                : Effect.void,
        ),
    read: ({ actions, tree, file }) => Effect.map(readCrate(actions, tree, file), ({ version }) => ({ manifestPath: version.file, currentVersion: version.current })),
    write: ({ actions, tree, file }, value) => Effect.map(readCrate(actions, tree, file), ({ version, catalog }) => patchManifests([version, ...catalog].map((row) => ({ ...row, value })))),
    readRegistry: Effect.fnUntraced(function* (actions, tree) {
        const { name, registry } = yield* readCrate(actions, tree, joinPathFragments(actions.projectGraphNode.data.root, MANIFEST));
        const releases = yield* readReleases(yield* Effect.fromNullishOr(name), { registry, cwd: tree.root });
        return Option.getOrNull(
            Option.map(
                Array.findFirst(releases, ({ yanked }) => !yanked),
                ({ version }) => ({ currentVersion: SemVer.format(version), logText: `the sparse index of ${registry ?? 'crates.io'}` }),
            ),
        );
    }),
    readRequirement: ({ actions, tree, file }, { data }) =>
        Effect.map(readCrate(actions, tree, file), ({ required }) => {
            const rows = required.filter(({ root }) => root === data.root);
            const stated = rows.find(({ current }) => current !== undefined);
            return Option.as(Array.head(rows), { currentVersion: stated?.current ?? null, dependencyCollection: stated?.at.join('.') ?? null });
        }),
    writeRequirements: ({ actions, tree, file }, versions) =>
        Effect.map(readCrate(actions, tree, file), ({ required }) => {
            const values = new Map([...versions].map(([{ data }, value]) => [data.root, value]));
            return patchManifests(required.filter(({ current }) => current !== undefined).flatMap((row) => Array.fromNullishOr(values.get(row.root)).map((value) => ({ ...row, value }))));
        }),
});

const { afterAllProjectsVersioned } = CargoVersionActions;

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default CargoVersionActions;
