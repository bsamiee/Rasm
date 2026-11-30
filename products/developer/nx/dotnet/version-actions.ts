import type { Tree } from '@nx/devkit';
import { texted, versionActions } from '@rasm/nx/release';
import { run, spawned } from '@rasm/nx/runtime';
import ast from '@xml-tools/ast';
import xml, { type DocumentCstNode } from '@xml-tools/parser';
import { Array, Cause, Effect, flow, identity, Option, Result, Schema, SemVer, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ manifest: Schema.String, releases: Schema.Array(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })) })) {}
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

const shipped = Effect.fnUntraced(function* (tree: Tree, version: string, files: Options['releases'][number]) {
    const [recorded, pending, release] = yield* Effect.all([texted(tree, files.shipped), texted(tree, files.unshipped), Effect.mapError(Effect.fromResult(SemVer.parse(version)), (cause) => new Cause.UnknownError(cause, `${version} is no semantic version`))]);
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
    readonly #stated = Schema.decodeUnknownOption(Options)(this.finalConfigForProject.versionActionsOptions);

    override readCurrentVersionFromRegistry(tree: Tree) {
        const search = ['package', 'search', this.projectGraphNode.name, '--exact-match', '--format', 'json'];
        const listed = Effect.flatMap(spawned(['dotnet', ...search], { cwd: tree.root }), Schema.decodeEffect(Found));
        return run(Effect.map(listed, ({ searchResult }) => Option.getOrNull(Array.findLast(searchResult, ({ packages }) => Array.last(packages)).pipe(Option.map(({ version }) => ({ currentVersion: version, logText: `dotnet ${search.join(' ')}` }))))));
    }

    override calculateNewVersion(currentVersion: string | null, newVersionInput: string, newVersionInputReason: string, newVersionInputReasonData: Record<string, unknown>, preid: string) {
        const held = Option.fromNullOr(currentVersion).pipe(Option.flatMap(flow(SemVer.parse, Result.getSuccess)), Option.exists(SemVer.isPrerelease));
        return super.calculateNewVersion(currentVersion, held && newVersionInputReason === 'DEPENDENCY_WAS_BUMPED' ? 'prerelease' : newVersionInput, newVersionInputReason, newVersionInputReasonData, preid);
    }

    override updateProjectVersion(tree: Tree, newVersion: string) {
        const releases = Option.toArray(this.#stated).flatMap(Struct.get('releases'));
        return Promise.all([super.updateProjectVersion(tree, newVersion), run(Effect.forEach(releases, (files) => shipped(tree, newVersion, files)))]).then(([logs, moved]) => [...logs, ...moved.flat()]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export default DotnetVersionActions;
