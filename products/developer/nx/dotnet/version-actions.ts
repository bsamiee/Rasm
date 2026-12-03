import type { Tree } from '@nx/devkit';
import { run, spawned } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/versioning';
import ast from '@xml-tools/ast';
import xml, { type DocumentCstNode } from '@xml-tools/parser';
import { Array, Cause, Effect, flow, identity, Option, Result, Schema, SemVer, String, Struct } from 'effect';
import { Tracking } from '#/targets';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ releases: Schema.Array(Tracking) });
const Found = Schema.fromJsonString(Schema.Struct({ searchResult: Schema.Array(Schema.Struct({ packages: Schema.Array(Schema.Struct({ version: Schema.String })) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = Effect.fnUntraced(function* (text: string, at: string) {
    const { cst, tokenVector, lexErrors, parseErrors } = xml.parse(text);
    const document = yield* Effect.fromOption(
        Option.liftPredicate(cst, (node): node is DocumentCstNode => node.name === 'document' && lexErrors.length + parseErrors.length === 0),
        () => new Cause.UnknownError([...lexErrors, ...parseErrors], `${at} does not parse as an MSBuild project file: ${[...lexErrors, ...parseErrors].map(({ message }) => message).join('; ')}`),
    );
    const groups = Array.fromNullishOr(ast.buildAst(document, tokenVector).rootElement).flatMap(({ subElements }) => subElements.filter(({ name }) => name === 'PropertyGroup'));
    const stated = Array.findLast(
        groups.flatMap(({ subElements }) => subElements.filter(({ name }) => name === 'Version')),
        ({ textContents }) => Array.findFirst(textContents, ({ text: version, position }) => Option.all({ version: Option.fromNullOr(version), position: Option.some(position) })),
    );
    return yield* Effect.fromOption(stated, () => new Cause.NoSuchElementError(`${at} states no Version property, which nx release reads and writes in the project file`));
});

const shipped = Effect.fnUntraced(function* (tree: Tree, version: string, files: typeof Tracking.Type) {
    const [recorded, pending, release] = yield* Effect.all([Effect.fromNullishOr(tree.read(files.shipped, 'utf-8')), Effect.fromNullishOr(tree.read(files.unshipped, 'utf-8')), Effect.mapError(Effect.fromResult(SemVer.parse(version)), (cause) => new Cause.UnknownError(cause, `${version} is no semantic version`))]);
    const [rows, comments] = Array.partition(
        pending.split('\n'),
        Result.liftPredicate((row: string) => !row.trimStart().startsWith(';'), identity),
    );
    const lines = rows.join('\n').trim();
    const moved = yield* Effect.when(
        Effect.sync(() => {
            tree.write(files.shipped, [recorded.trimEnd(), `## Release ${release.pipe(SemVer.release, SemVer.format)}\n\n${lines}\n`].filter(String.isNonEmpty).join('\n\n'));
            tree.write(files.unshipped, comments.map((comment) => `${comment}\n`).join(''));
            return `Unshipped rules of ${files.unshipped} moved to ${files.shipped} under release ${version}`;
        }),
        Effect.succeed(String.isNonEmpty(lines) && !SemVer.isPrerelease(release)),
    );
    return Option.toArray(moved);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class DotnetVersionActions extends versionActions({
    read: (text, at) => Effect.map(located(text, at), Struct.get('version')),
    write: (text, version, at) => Effect.map(located(text, at), ({ position }) => `${text.slice(0, position.startOffset)}${version}${text.slice(position.endOffset + 1)}`),
}) {
    override readCurrentVersionFromRegistry(tree: Tree) {
        const search = ['package', 'search', this.projectGraphNode.name, '--exact-match', '--prerelease', '--format', 'json'];
        const listed = Effect.flatMap(spawned(['dotnet', ...search], { cwd: tree.root }), Schema.decodeEffect(Found));
        return run(
            Effect.map(listed, ({ searchResult }) => {
                const versions = Array.getSuccesses(searchResult.flatMap(({ packages }) => packages.map(({ version }) => SemVer.parse(version))));
                const highest = Option.map(Option.liftPredicate(versions, Array.isArrayNonEmpty), Array.max(SemVer.Order));
                return Option.getOrNull(Option.map(highest, (version) => ({ currentVersion: SemVer.format(version), logText: `dotnet ${search.join(' ')}` })));
            }),
        );
    }

    override calculateNewVersion(currentVersion: string | null, newVersionInput: string, newVersionInputReason: string, newVersionInputReasonData: Record<string, unknown>, preid: string) {
        const held = Option.fromNullOr(currentVersion).pipe(Option.flatMap(flow(SemVer.parse, Result.getSuccess)), Option.exists(SemVer.isPrerelease));
        return super.calculateNewVersion(currentVersion, held && newVersionInputReason === 'DEPENDENCY_WAS_BUMPED' ? 'prerelease' : newVersionInput, newVersionInputReason, newVersionInputReasonData, preid);
    }

    override updateProjectVersion(tree: Tree, newVersion: string) {
        const moved = Effect.flatMap(Schema.decodeUnknownEffect(Options)(this.finalConfigForProject.versionActionsOptions), ({ releases }) => Effect.forEach(releases, (files) => shipped(tree, newVersion, files)));
        return Promise.all([super.updateProjectVersion(tree, newVersion), run(moved)]).then(([logs, notes]) => [...logs, ...notes.flat()]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export default DotnetVersionActions;
