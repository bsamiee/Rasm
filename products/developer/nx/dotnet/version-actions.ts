import { basename } from 'node:path';
import { joinPathFragments, type Tree } from '@nx/devkit';
import { runtime } from '@rasm/nx/runtime';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, flow, identity, Match, Option, Predicate, Record, Result, Schema, SemVer, Stream, String } from 'effect';
import { Xml, Yaml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { VersionActions } from 'nx/release';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_YAK_SOURCE = 'https://yak.rhino3d.com';
const START_TAG = /^<(?:[^>"']|"[^"]*"|'[^']*')*>/u;
const VERSION_BODY = /^(?:<!--[\s\S]*?-->|[^<])*?(?=<\/Version\s*>)/u;
const YAK_QUOTED_VERSION = /^(?<bom>\uFEFF?)(?<prefix>version:[ \t]*)(?<quote>['"])(?<value>[^\r\n]*?)\k<quote>(?<suffix>[ \t]*(?:#[^\r\n]*)?)(?=\r?$)/mu;
const YAK_PLAIN_VERSION = /^(?<bom>\uFEFF?)(?<prefix>version:[ \t]*)(?<value>[^#\r\n]+?)(?<suffix>[ \t]*(?:#[^\r\n]*)?)(?=\r?$)/mu;

// --- [MODELS] --------------------------------------------------------------------------

class ManifestOptions extends Schema.Opaque<ManifestOptions>()(
    Schema.Struct({
        manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        releases: Schema.Array(Schema.Struct({ shipped: Schema.NonEmptyString, unshipped: Schema.NonEmptyString })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        yak: Schema.optionalKey(
            Schema.Struct({
                name: Schema.NonEmptyString,
                source: Schema.optionalKey(Schema.NonEmptyString),
            }),
        ),
    }),
) {}

const YakManifest = Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString });

class YakRegistryVersion extends Schema.Opaque<YakRegistryVersion>()(
    Schema.Struct({
        version: Schema.String,
        distributions: Schema.Array(Schema.Struct({ filename: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
) {}

const YakRegistryVersions = Schema.Array(YakRegistryVersion);

const Search = Schema.fromJsonString(Schema.Struct({ searchResult: Schema.Array(Schema.Struct({ packages: Schema.Array(Schema.Struct({ version: Schema.String })) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = (raw: unknown): ManifestOptions => Option.getOrElse(Schema.decodeUnknownOption(ManifestOptions)(raw), () => ({ manifests: [], releases: [] }));
const lineStarts = (text: string): readonly number[] => [text.startsWith('\uFEFF') ? 1 : 0, ...[...text.matchAll(/\r\n|\r|\n/gu)].map((match) => match.index + match[0].length)];

const findVersionElements = (events: readonly Xml.Event[]) =>
    events.reduce<{
        readonly stack: readonly string[];
        readonly found: readonly { readonly line: number; readonly column: number; readonly text: string }[];
        readonly open: { readonly line: number; readonly column: number; readonly text: string } | undefined;
    }>(
        (state, event) =>
            Match.value(event).pipe(
                Match.tag('StartElement', ({ name, line, column }) => {
                    const stack = Array.append(state.stack, name);
                    const open = stack.length === 3 && stack[1] === 'PropertyGroup' && name === 'Version' && line !== undefined && column !== undefined ? { line, column, text: '' } : state.open;
                    return { stack, found: state.found, open };
                }),
                Match.tag('Text', ({ text }) => (state.open !== undefined && state.stack.length === 3 ? { stack: state.stack, found: state.found, open: { line: state.open.line, column: state.open.column, text: `${state.open.text}${text}` } } : state)),
                Match.tag('EndElement', () => {
                    const found = state.open !== undefined && state.stack.length === 3 && String.isNonEmpty(state.open.text.trim()) ? Array.append(state.found, state.open) : state.found;
                    return { stack: state.stack.slice(0, -1), found, open: state.stack.length === 3 ? undefined : state.open };
                }),
                Match.orElse(() => state),
            ),
        { stack: [], found: [], open: undefined },
    ).found;

const splitVersion = Effect.fnUntraced(function* (text: string, at: string) {
    const events = yield* Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString({ positions: true })), Stream.runCollect);
    const target = yield* Effect.fromOption(Array.last(findVersionElements(events)), () => new Cause.NoSuchElementError(`${at}: no Version property in a PropertyGroup`));
    const lineStart = yield* Effect.fromNullishOr(lineStarts(text)[target.line - 1]).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${at}: unable to locate Version element`)));
    const tagStart = lineStart + target.column - 1;
    const openTag = yield* Effect.fromNullishOr(START_TAG.exec(text.slice(tagStart))?.[0]).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${at}: unable to parse Version opening tag`)));
    const valueStart = tagStart + openTag.length;
    const body = yield* Effect.fromNullishOr(VERSION_BODY.exec(text.slice(valueStart))?.[0]).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${at}: no closing Version tag in PropertyGroup`)));
    return [text.slice(0, valueStart), target.text.trim(), text.slice(valueStart + body.length)] as const;
});

const readYakVersion = (text: string, at: string) =>
    Effect.fromResult(Yaml.parse(text)).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(YakManifest)),
        Effect.mapBoth({
            onSuccess: ({ version }) => version,
            onFailure: (cause) => new Cause.UnknownError(cause, `${at} states no version`),
        }),
    );

const replaceYakVersion = (text: string, version: string): Option.Option<string> =>
    Option.fromNullishOr(YAK_QUOTED_VERSION.exec(text) ?? YAK_PLAIN_VERSION.exec(text)).pipe(
        Option.flatMap((match) => Option.fromUndefinedOr(match.groups).pipe(Option.map(({ bom = '', prefix = '', quote = '', suffix = '' }) => `${text.slice(0, match.index)}${bom}${prefix}${quote}${version}${quote}${suffix}${text.slice(match.index + match[0].length)}`))),
    );

const writeYakVersion = Effect.fnUntraced(function* (text: string, version: string, at: string) {
    yield* readYakVersion(text, at);
    const updated = yield* Effect.fromOption(replaceYakVersion(text, version), () => new Cause.NoSuchElementError(`${at} states no version`));
    const reread = yield* readYakVersion(updated, at);
    return yield* reread === version ? Effect.succeed(updated) : Effect.fail(new Cause.UnknownError(reread, `${at} states version ${reread} once ${version} is written`));
});

const moveRules = Effect.fnUntraced(function* (tree: Tree, release: string, { shipped, unshipped }: ManifestOptions['releases'][number]) {
    const [released, pending] = yield* Effect.all([versionActions.readText(tree, shipped), versionActions.readText(tree, unshipped)]);
    const [rows, comments] = Array.partition(
        pending.replaceAll('\r\n', '\n').split('\n'),
        Result.liftPredicate((row: string) => !row.trimStart().startsWith(';'), identity),
    );
    const rules = rows.join('\n').trim();
    return String.isEmpty(rules) ? {} : { [shipped]: [released.trimEnd(), `## Release ${release}\n\n${rules}\n`].filter(String.isNonEmpty).join('\n\n'), [unshipped]: comments.map((comment) => `${comment}\n`).join('') };
});

const latestSemver = (versions: readonly string[], logText: string) =>
    Array.match(Array.getSuccesses(versions.map(SemVer.parse)), {
        onEmpty: () => null,
        onNonEmpty: (found) => ({ currentVersion: SemVer.format(Array.max(found, SemVer.Order)), logText }),
    });

const readYakRegistry = Effect.fnUntraced(function* (yakName: string, source: string, file: string | undefined) {
    const url = `${source.replace(/\/+$/u, '')}/versions/${encodeURIComponent(yakName)}`;
    const listed = yield* HttpClient.get(url).pipe(
        Effect.flatMap(
            HttpClientResponse.matchStatus({
                404: () => Effect.succeed(Array.empty<YakRegistryVersion>()),
                orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(HttpClientResponse.schemaBodyJson(YakRegistryVersions))),
            }),
        ),
        Effect.provide(FetchHttpClient.layer),
    );
    return Option.fromUndefinedOr(file).pipe(
        Option.match({
            onSome: (filePath) => {
                const archive = basename(filePath.replaceAll('\\', '/'));
                const wanted = archive.toLowerCase();
                const found = listed.find(({ distributions }) => distributions.some(({ filename }) => filename.toLowerCase() === wanted));
                return found === undefined ? null : { currentVersion: found.version, logText: `${url} (${archive})` };
            },
            onNone: () =>
                latestSemver(
                    listed.map(({ version }) => version),
                    url,
                ),
        }),
    );
});

const readNugetRegistry = Effect.fnUntraced(function* (projectName: string, root: string) {
    const search = ['dotnet', 'package', 'search', projectName, '--exact-match', '--prerelease', '--format', 'json'] as const;
    const { stdout } = yield* run(search, { cwd: root });
    const { searchResult } = yield* Schema.decodeEffect(Search)(stdout);
    return latestSemver(
        searchResult.flatMap(({ packages }) => packages.map(({ version }) => version)),
        search.join(' '),
    );
});

// --- [SERVICES] ------------------------------------------------------------------------

class DotnetVersionActions extends VersionActions {
    override readonly excludeManifestsFromFormatting = true;

    override get validManifestFilenames(): string[] {
        return [...decodeOptions(this.finalConfigForProject.versionActionsOptions).manifests];
    }

    override readCurrentVersionFromSourceManifest(tree: Tree) {
        const [manifest] = this.validManifestFilenames;
        const { root } = this.projectGraphNode.data;
        return runtime(
            Effect.gen(function* () {
                const file = yield* Effect.fromNullishOr(manifest).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${root}: no manifest configured for version actions`)));
                const manifestPath = joinPathFragments(root, file);
                const text = yield* versionActions.readText(tree, manifestPath);
                const currentVersion = basename(manifestPath) === 'manifest.yml' ? yield* readYakVersion(text, manifestPath) : (yield* splitVersion(text, manifestPath))[1];
                return { currentVersion, manifestPath };
            }),
        );
    }

    override readCurrentVersionFromRegistry(tree: Tree, metadata?: Record<string, unknown>) {
        const { name: projectName } = this.projectGraphNode;
        const { yak } = decodeOptions(this.finalConfigForProject.versionActionsOptions);
        const file = Predicate.isString(metadata?.['file']) && String.isNonEmpty(metadata['file']) ? metadata['file'] : undefined;
        return yak !== undefined || file?.endsWith('.yak') === true ? runtime(readYakRegistry(yak?.name ?? projectName, yak?.source ?? DEFAULT_YAK_SOURCE, file)) : runtime(readNugetRegistry(projectName, tree.root));
    }

    override readCurrentVersionOfDependency() {
        return Promise.resolve({ currentVersion: null, dependencyCollection: null });
    }

    override updateProjectVersion(tree: Tree, newVersion: string) {
        const { releases } = decodeOptions(this.finalConfigForProject.versionActionsOptions);
        const targets = this.manifestsToUpdate;
        return runtime(
            Effect.gen(function* () {
                const version = yield* Effect.fromResult(SemVer.parse(newVersion));
                const written = yield* Effect.forEach(
                    targets,
                    Effect.fnUntraced(function* ({ manifestPath }) {
                        const text = yield* versionActions.readText(tree, manifestPath);
                        const nextText = yield* basename(manifestPath) === 'manifest.yml' ? writeYakVersion(text, newVersion, manifestPath) : splitVersion(text, manifestPath).pipe(Effect.map(([before, , after]) => `${before}${newVersion}${after}`));
                        return { [manifestPath]: nextText };
                    }),
                );
                const moves = yield* Effect.forEach(SemVer.isPrerelease(version) ? [] : releases, (files) => moveRules(tree, SemVer.format(version), files));
                return [...written, ...moves].flatMap(Record.toEntries).map(([file, content]) => {
                    tree.write(file, content);
                    return `Updated ${file}`;
                });
            }),
        );
    }

    override updateProjectDependencies() {
        return Promise.resolve([]);
    }

    override calculateNewVersion(currentVersion: string | null, newVersionInput: string, newVersionInputReason: string, newVersionInputReasonData: Record<string, unknown>, preid: string) {
        const prerelease = newVersionInputReason === 'DEPENDENCY_WAS_BUMPED' && SemVer.parse(currentVersion ?? '').pipe(Result.getSuccess, Option.exists(SemVer.isPrerelease));
        return super.calculateNewVersion(currentVersion, prerelease ? 'prerelease' : newVersionInput, newVersionInputReason, newVersionInputReasonData, preid);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export default DotnetVersionActions;
