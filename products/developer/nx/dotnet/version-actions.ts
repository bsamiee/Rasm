import type { Tree } from '@nx/devkit';
import { run, spawned } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/versioning';
import ast from '@xml-tools/ast';
import xml, { type DocumentCstNode } from '@xml-tools/parser';
import { Array, Cause, Effect, identity, Option, Result, Schema, SemVer, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ releases: Schema.Array(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })) });
const Search = Schema.fromJsonString(Schema.Struct({ searchResult: Schema.Array(Schema.Struct({ packages: Schema.Array(Schema.Struct({ version: Schema.String })) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const splitVersion = (text: string, at: string) => {
    const { cst, tokenVector } = xml.parse(text);
    return Option.liftPredicate(cst, (node): node is DocumentCstNode => node.name === 'document').pipe(
        Option.flatMapNullishOr((document) => ast.buildAst(document, tokenVector).rootElement),
        Option.map(({ subElements }) => subElements.filter(({ name }) => name === 'PropertyGroup').flatMap((group) => group.subElements.filter(({ name }) => name === 'Version'))),
        Option.flatMap(Array.findLast(({ textContents }) => Array.head(textContents))),
        Option.map(({ position: { startOffset, endOffset } }) => [text.slice(0, startOffset), text.slice(startOffset, endOffset + 1), text.slice(endOffset + 1)] as const),
        Effect.fromOption(() => new Cause.NoSuchElementError(`${at} states no Version property, which nx release reads and writes in the project file`)),
    );
};

const moveRules = Effect.fnUntraced(function* (tree: Tree, release: string, { shipped, unshipped }: (typeof Options.Type)['releases'][number]) {
    const [released, pending] = yield* Effect.all([Effect.fromNullishOr(tree.read(shipped, 'utf-8')), Effect.fromNullishOr(tree.read(unshipped, 'utf-8'))]);
    const [rows, comments] = Array.partition(
        pending.split('\n'),
        Result.liftPredicate((row: string) => !row.trimStart().startsWith(';'), identity),
    );
    const rules = rows.join('\n').trim();
    if (String.isEmpty(rules)) {
        return [];
    }
    tree.write(shipped, [released.trimEnd(), `## Release ${release}\n\n${rules}\n`].filter(String.isNonEmpty).join('\n\n'));
    tree.write(unshipped, comments.map((comment) => `${comment}\n`).join(''));
    return [`Unshipped rules of ${unshipped} moved to ${shipped} under release ${release}`];
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class DotnetVersionActions extends versionActions({
    read: (text, at) => Effect.map(splitVersion(text, at), ([, version]) => version),
    write: (text, version, at) => Effect.map(splitVersion(text, at), ([before, , after]) => `${before}${version}${after}`),
}) {
    override readCurrentVersionFromRegistry(tree: Tree) {
        const search = ['dotnet', 'package', 'search', this.projectGraphNode.name, '--exact-match', '--prerelease', '--format', 'json'] as const;
        return run(
            Effect.gen(function* () {
                const { searchResult } = yield* Effect.flatMap(spawned(search, { cwd: tree.root }), Schema.decodeEffect(Search));
                const versions = Array.getSuccesses(searchResult.flatMap(({ packages }) => packages.map(({ version }) => SemVer.parse(version))));
                return Array.match(versions, { onEmpty: () => null, onNonEmpty: (found) => ({ currentVersion: SemVer.format(Array.max(found, SemVer.Order)), logText: search.join(' ') }) });
            }),
        );
    }

    override calculateNewVersion(currentVersion: string | null, newVersionInput: string, newVersionInputReason: string, newVersionInputReasonData: Record<string, unknown>, preid: string) {
        const prerelease = newVersionInputReason === 'DEPENDENCY_WAS_BUMPED' && Option.exists(Result.getSuccess(SemVer.parse(currentVersion ?? '')), SemVer.isPrerelease);
        return super.calculateNewVersion(currentVersion, prerelease ? 'prerelease' : newVersionInput, newVersionInputReason, newVersionInputReasonData, preid);
    }

    override updateProjectVersion(tree: Tree, newVersion: string) {
        const moves = Effect.gen({ self: this }, function* () {
            const [version, { releases }] = yield* Effect.all([Effect.fromResult(SemVer.parse(newVersion)), Schema.decodeUnknownEffect(Options)(this.finalConfigForProject.versionActionsOptions)]);
            return yield* Effect.forEach(SemVer.isPrerelease(version) ? [] : releases, (files) => moveRules(tree, version.pipe(SemVer.release, SemVer.format), files));
        });
        return Promise.all([super.updateProjectVersion(tree, newVersion), run(moves)]).then(([logs, notes]) => [...logs, ...notes.flat()]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export default DotnetVersionActions;
