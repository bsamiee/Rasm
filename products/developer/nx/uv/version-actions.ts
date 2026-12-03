import { join } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type ProjectGraphProjectNode, type Tree } from '@nx/devkit';
import { spawn } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/versioning';
import { clean, eq, explain, RANGE_PATTERN, satisfies } from '@renovatebot/pep440';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue, SemVer, Stream, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { MANIFEST } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLAUSE = new RegExp(RANGE_PATTERN, 'iu');
const LOWER_BOUNDS = new Set(['==', '===', '~=', '>=']);
const PRERELEASES: Readonly<Record<string, string>> = { a: 'alpha', b: 'beta', rc: 'rc' };

// --- [MODELS] --------------------------------------------------------------------------

const Table = Schema.Record(Schema.String, Schema.Unknown);
const Manifest = (requirement: Schema.Codec<string>) =>
    Schema.StructWithRest(
        Schema.Struct({
            project: Schema.StructWithRest(
                Schema.Struct({
                    name: Schema.String,
                    version: Schema.String,
                    dependencies: Schema.Array(requirement).pipe(Schema.optionalKey),
                    'optional-dependencies': Schema.Record(Schema.String, Schema.Array(requirement)).pipe(Schema.optionalKey),
                }),
                [Table],
            ),
            'dependency-groups': Schema.Record(Schema.String, Schema.Array(Schema.Union([requirement, Table]))).pipe(Schema.optionalKey),
        }),
        [Table],
    );
const Pylock = Schema.Struct({ packages: Schema.Tuple([Schema.Struct({ version: Schema.String })]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalize = (name: string) => name.toLowerCase().replaceAll(/[-_.]+/gu, '-');

const semver = (version: string) =>
    Option.fromNullishOr(explain(version)).pipe(
        Option.flatMap(({ release: [major = 0, minor = 0, micro = 0], pre }) => Option.getSuccess(SemVer.fromInput({ major, minor, patch: micro, prerelease: Array.fromNullishOr(pre).flatMap(([id = '', number = 0]) => [PRERELEASES[id] ?? id, number]) }))),
        Option.map(SemVer.format),
        Option.filter((form) => eq(form, version)),
        Effect.fromOption(() => new Cause.UnknownError(version, `${version}: has an epoch, post, dev, or local part, or more than three release numbers, which SemVer cannot state`)),
    );

const pep440 = (version: string) =>
    Effect.fromOption(
        Option.filter(Option.fromNullishOr(clean(version)), (form) => explain(form)?.is_postrelease === false),
        () => new Cause.UnknownError(version, `${version}: has no PEP 440 form; use a prerelease id of alpha, beta, or rc`),
    );

const parseRequirement = (row: string) => {
    const { head = '', name = '', specifier = '', marker = '' } = /^(?<head>\s*(?<name>[a-z0-9](?:[a-z0-9._-]*[a-z0-9])?)\s*(?:\[[^\]]*\])?)(?<specifier>[^;]*)(?<marker>.*)$/isu.exec(row)?.groups ?? {};
    return { head, name: normalize(name), specifier, marker, bounded: String.isNonEmpty(specifier.trim()) };
};

const parse = (text: string, requirement: Schema.Codec<string> = Schema.String) => Effect.flatMap(Effect.fromResult(Toml.parse(text)), Schema.decodeUnknownEffect(Manifest(requirement)));

const read = (tree: Tree, { data }: ProjectGraphProjectNode) =>
    Effect.fromNullishOr(tree.read(joinPathFragments(data.root, MANIFEST), 'utf-8')).pipe(
        Effect.flatMap((text) => parse(text)),
        Effect.map(({ project: { name, version, dependencies = [], 'optional-dependencies': extras = {} }, 'dependency-groups': groups = {} }) => ({
            name: normalize(name),
            version,
            requirements: Record.toEntries({ dependencies, ...Record.mapKeys(extras, (extra) => `optional-dependencies.${extra}`), ...Record.mapKeys(groups, (group) => `dependency-groups.${group}`) }).flatMap(([collection, rows]) =>
                rows.filter(Predicate.isString).map((row) => ({ collection, ...parseRequirement(row) })),
            ),
        })),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const UvVersionActions = versionActions(import.meta.url, {
    manifest: MANIFEST,
    lock: ['uv', 'lock', '--no-locked'],
    read: ({ text }) =>
        Effect.bindTo(
            Effect.flatMap(parse(text), ({ project: { version } }) => semver(version)),
            'currentVersion',
        ),
    write: ({ file, text }, next) => Effect.map(Effect.all([parse(text), pep440(next)]), ([manifest, version]) => ({ [file]: patch(text, { ...manifest, project: { ...manifest.project, version } }) })),
    readRegistry: Effect.fnUntraced(function* ({ projectGraphNode }, tree) {
        const { name } = yield* read(tree, projectGraphNode);
        const compile = ['uv', '--color', 'never', 'pip', 'compile', '-', '--no-deps', '--quiet', '--format', 'pylock.toml'] as const;
        const stdout = yield* spawn(compile, { cwd: join(tree.root, projectGraphNode.data.root), stdin: Stream.encodeText(Stream.make(name)) });
        const { packages } = yield* Effect.flatMap(Effect.fromResult(Toml.parse(stdout)), Schema.decodeUnknownEffect(Pylock));
        return { currentVersion: yield* semver(packages[0].version), logText: compile.join(' ') };
    }),
    readRequirement: Effect.fnUntraced(
        function* ({ actions, tree }, node) {
            const [{ requirements }, dependency] = yield* Effect.all([read(tree, actions.projectGraphNode), read(tree, node)]);
            const named = requirements.filter(({ name }) => name === dependency.name);
            const requirement = named.find(Struct.get('bounded'));
            return Option.as(Array.head(named), { currentVersion: requirement === undefined ? null : yield* semver(dependency.version), dependencyCollection: requirement?.collection ?? null });
        },
        Effect.catchNoSuchElement,
        Effect.map(Option.flatten),
    ),
    writeRequirements: Effect.fnUntraced(function* ({ tree, file, text }, versions) {
        const floors = new Map(yield* Effect.forEach(versions, ([node, version]) => Effect.all([Effect.map(read(tree, node), Struct.get('name')), pep440(version)])));
        const raise = SchemaGetter.transformEffect((row: string, options) => {
            const { head, name, specifier, marker, bounded } = parseRequirement(row);
            const version = floors.get(name);
            if (version === undefined || !bounded) {
                return Effect.succeed(row);
            }
            const { release = [] } = explain(version) ?? {};
            const next = specifier
                .split(',')
                .map((clause) => {
                    const { operator = '', version: bound = version } = CLAUSE.exec(clause)?.groups ?? {};
                    const { length } = explain(bound)?.release ?? release;
                    return LOWER_BOUNDS.has(operator) ? clause.replace(bound, length < release.length ? release.slice(0, length).join('.') : version) : clause;
                })
                .join(',');
            return satisfies(version, next) ? Effect.succeed(`${head}${next}${marker}`) : Effect.fail(new SchemaIssue.InvalidValue({ message: `${row}: excludes the released ${version} once each lower bound moves to it` }, row, options));
        });
        return floors.size === 0 ? {} : { [file]: patch(text, yield* parse(text, Schema.String.pipe(Schema.decode({ decode: raise, encode: SchemaGetter.passthrough() })))) };
    }),
});

const { afterAllProjectsVersioned } = UvVersionActions;

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default UvVersionActions;
