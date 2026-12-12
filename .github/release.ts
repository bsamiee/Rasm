import assert from 'node:assert/strict';
import { env } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync, readCachedProjectGraph, readJsonFile, type ProjectGraph, type TargetConfiguration } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { release, releaseChangelog, releaseVersion } from 'nx/release';

// --- [MODELS] ----------------------------------------------------------------------------

class Note extends Schema.Opaque<Note>()(Schema.Struct({ project: Schema.NonEmptyString, tag: Schema.NonEmptyString, prerelease: Schema.Boolean, contents: Schema.String })) {}

class Dispatch extends Schema.Opaque<Dispatch>()(Schema.Struct(Struct.Record(['GITHUB_SHA', 'GITHUB_REF', 'GITHUB_RUN_ID', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY'], Schema.NonEmptyString))) {}

const noteJson = Schema.fromJsonString(Note);
const readNote = Schema.decodeUnknownSync(noteJson);
const writeNote = Schema.encodeSync(noteJson);
const writePlan = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const readDispatch = Schema.decodeUnknownSync(Dispatch);
const readNames = Schema.decodeUnknownSync(Schema.NonEmptyArray(Schema.NonEmptyString));
const readCredentials = Schema.decodeUnknownSync(Schema.Struct({ credentials: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) }));
const readCommitMessage = Schema.decodeUnknownSync(Schema.Struct({ release: Schema.Struct({ git: Schema.Struct({ commitMessage: Schema.NonEmptyString }) }) }));
const readDraft = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.NullOr(Schema.Struct({ isDraft: Schema.Boolean }))));

// --- [OPERATIONS] ------------------------------------------------------------------------

const command = (program: 'git' | 'gh', args: readonly string[], input?: string) => run([program, ...args], { stdin: Stream.fromIterable(Array.fromNullishOr(input)).pipe(Stream.encodeText), stderr: 'inherit' }).pipe(Effect.map(({ stdout }) => stdout.trimEnd()));
const git = (...args: readonly string[]) => command('git', args);
const append = (file: string, contents: string) => FileSystem.FileSystem.use((fs) => fs.writeFileString(file, contents, { flag: 'a' }));

const { PROJECTS, SPECIFIER, DRY_RUN } = env;
const selection = { projects: PROJECTS?.match(/[^,\s]+/gu) ?? [], ...(SPECIFIER && { specifier: SPECIFIER }) };
const stage = { stageChanges: true, gitCommit: false, gitTag: false, gitPush: false };

const version = Effect.fnUntraced(function* () {
    assert.equal(yield* git('diff', '--cached', '--name-only'), '', 'The release index already contains staged changes');
    const { projectsVersionData, releaseGraph } = yield* Effect.promise(() => releaseVersion({ ...selection, ...stage }));
    const { projectChangelogs = {} } = yield* Effect.promise(() => releaseChangelog({ ...stage, releaseGraph, versionData: projectsVersionData, createRelease: false, forceChangelogGeneration: true, deleteVersionPlans: true }));
    const changed = Record.toEntries(projectsVersionData).filter(([, { newVersion, dockerVersion }]) => Predicate.isNotNullish(newVersion ?? dockerVersion));
    const notes = changed.map(([project, { newVersion, dockerVersion }]) => {
        const entry = projectChangelogs[project];
        assert.ok(entry && [newVersion, dockerVersion].includes(entry.releaseVersion.rawVersion), `Nx returned missing or mismatched release notes for ${project}`);
        const {
            contents,
            releaseVersion: { gitTag, isPrerelease },
        } = entry;
        return Note.make({ project, tag: gitTag, prerelease: isPrerelease, contents });
    });
    assert.equal(Record.keys(projectChangelogs).length, notes.length, 'Nx returned unexpected release notes');
    assert.equal(new Set(notes.map(({ tag }) => tag)).size, notes.length, 'Nx returned duplicate release tags');
    assert.equal((yield* git('diff', '--cached', '--name-only')) !== '', notes.length > 0, 'Staged version changes and Nx release notes disagree');
    return notes;
});

const recover = Effect.fnUntraced(function* (commit: string, { GITHUB_SHA, GITHUB_RUN_ID }: Dispatch) {
    const [parent, runId, listed] = (yield* git('show', '-s', '--format=%P%n%(trailers:key=Actions-Run,valueonly,separator=%00)%n%(trailers:key=Actions-Tags,valueonly,separator=%00)', commit)).split('\n');
    assert.ok(parent === GITHUB_SHA && runId === GITHUB_RUN_ID && listed, 'Release commit does not match this dispatch');
    const tags = listed.split(' ');
    assert.ok(tags.every(Boolean) && new Set(tags).size === tags.length, 'Invalid or duplicate tags in the release commit');
    const entries = yield* git('for-each-ref', '--format=%(refname:strip=2)%00%(*objectname)%00%(contents:subject)', ...tags.map((tag) => `refs/tags/${tag}`));
    const notes = entries.split('\n').map((line) => {
        const [tag, target, body] = line.split('\0');
        assert.ok(tag && target === commit && body, `${tag ?? 'Missing tag'} does not identify the release commit`);
        const note = readNote(body);
        assert.equal(note.tag, tag, 'Release notes identify a different tag');
        return note;
    });
    assert.deepEqual(new Set(notes.map(({ tag }) => tag)), new Set(tags), 'Missing annotated release tags');
    return notes;
});

const seal = Effect.fnUntraced(function* (notes: Array.NonEmptyReadonlyArray<Note>, { GITHUB_REF, GITHUB_SHA, GITHUB_RUN_ID }: Dispatch) {
    const tags = notes.map(({ tag }) => tag);
    const { commitMessage } = readCommitMessage(readJsonFile<object>('nx.json')).release.git;
    yield* git('commit', '-m', commitMessage, '-m', `Actions-Run: ${GITHUB_RUN_ID}\nActions-Tags: ${tags.join(' ')}`);
    yield* Effect.forEach(notes, (note) => command('git', ['tag', '--annotate', '--cleanup=verbatim', '--file=-', '--', note.tag], writeNote(note)), { discard: true });
    yield* command('gh', ['auth', 'setup-git']);
    yield* git('push', '--atomic', `--force-with-lease=${GITHUB_REF}:${GITHUB_SHA}`, 'origin', `HEAD:${GITHUB_REF}`, ...tags.map((tag) => `refs/tags/${tag}`));
    return yield* git('rev-parse', 'HEAD');
});

const ensureDraft = Effect.fnUntraced(function* ({ tag, prerelease, contents }: Note) {
    const query = 'query($owner: String!, $name: String!, $tag: String!) { repository(owner: $owner, name: $name) { release(tagName: $tag) { isDraft } } }';
    const existing = readDraft(yield* command('gh', ['api', 'graphql', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${tag}`, '-f', `query=${query}`, '--jq', '.data.repository.release | tojson']));
    return yield* Option.match(Option.fromNullishOr(existing), {
        onSome: ({ isDraft }) => Effect.succeed(isDraft),
        onNone: () => command('gh', ['release', 'create', '--verify-tag', '--draft', `--prerelease=${prerelease}`, '--title', tag, '--notes-file=-', '--', tag], contents).pipe(Effect.as(true)),
    });
});

const dependencies = (graph: ProjectGraph, frontier: ReadonlySet<string>, seen: ReadonlySet<string> = new Set()): ReadonlySet<string> => {
    const visited = seen.union(frontier);
    const next = new Set(Array.fromIterable(frontier).flatMap((name) => (graph.dependencies[name] ?? []).map(({ target }) => target).filter((target) => Record.has(graph.nodes, target)))).difference(visited);
    return next.size === 0 ? visited : dependencies(graph, next, visited);
};

const publishTarget = 'nx-release-publish';
const lanes = { unreal: 'unreal', chrome: 'browser' } as const;

const route = (graph: ProjectGraph, notes: readonly Note[]) => {
    const rows = notes.map(({ project, tag }) => {
        const node = graph.nodes[project];
        assert.ok(node, `Release project ${project} is missing from the Nx graph`);
        const { metadata, targets = {} } = node.data;
        const technologies = metadata?.technologies ?? [];
        const attach = Record.has(targets, 'attach');
        const publish = targets[publishTarget];
        const lane = Array.findFirst(Record.keys(lanes), (technology) => technologies.includes(technology)).pipe(
            Option.map((technology) => lanes[technology]),
            Option.getOrElse(() => 'deliver' as const),
        );
        assert.ok(lane !== 'unreal' || (attach && publish === undefined), `No Unreal attachment plan for ${project}`);
        return { project, tag, attach, publish, targets, metadata, lane };
    });
    const { browser = [], deliver = [], unreal = [] } = Object.groupBy(rows, ({ lane }) => lane);
    const projects = (members: typeof rows, target: 'attach' | 'publish') =>
        members
            .filter((row) => row[target])
            .map(Struct.get('project'))
            .join(',');
    const destinations = (members: typeof rows) => ({ attach: projects(members, 'attach'), publish: projects(members, 'publish') });
    const publishing = deliver.filter(({ publish }) => publish !== undefined);
    const native = new Set(Array.fromIterable(dependencies(graph, new Set(deliver.filter(({ attach, publish }) => attach || publish !== undefined).map(({ project }) => project)))).flatMap((project) => graph.nodes[project]?.data.metadata?.technologies ?? []));
    const publishers = Array.dedupe(publishing.flatMap(({ publish }) => publish?.metadata?.technologies ?? []));
    const credentials = Array.dedupe(
        publishing.flatMap(({ targets }) =>
            Record.toEntries<string, TargetConfiguration<unknown>>(targets)
                .filter(([name]) => name === publishTarget || name.startsWith(`${publishTarget}--`))
                .flatMap(([, { configurations, options }]) => readCredentials(configurations?.['release'] ?? {}).credentials ?? readCredentials(options ?? {}).credentials ?? []),
        ),
    );
    const engines = Object.groupBy(
        unreal.flatMap(({ metadata, project }) => readNames(metadata?.['engines']).map((engine) => ({ engine, project }))),
        ({ engine }) => engine,
    );
    return {
        browser: destinations(browser),
        deliver: { ...destinations(deliver), cmake: native.has('cpp'), codesign: native.has('swift') || native.has('xcode'), publishers, credentials },
        unreal: Record.toEntries(engines).map(([engine, members = []]) => ({ engine, projects: members.map(Struct.get('project')).join(',') })),
        assetTags: rows.filter(({ attach }) => attach).map(({ tag }) => tag),
    };
};

// --- [COMPOSITION] -----------------------------------------------------------------------

const loadGraph = () => Effect.promise(() => createProjectGraphAsync());
const deliver = Effect.fnUntraced(function* (notes: Array.NonEmptyReadonlyArray<Note>, dispatch: Dispatch, resumed: Option.Option<string>) {
    const graph = yield* Option.match(resumed, {
        onSome: loadGraph,
        onNone: () => Result.try(readCachedProjectGraph).pipe(Result.match({ onSuccess: Effect.succeed, onFailure: loadGraph })),
    });
    const plan = route(graph, notes);
    const commit = yield* resumed.pipe(
        Option.map(Effect.succeed),
        Option.getOrElse(() => seal(notes, dispatch)),
    );
    const pending = yield* Effect.filter(notes, ensureDraft, { concurrency: 4 });
    yield* append(dispatch.GITHUB_OUTPUT, `commit=${commit}\nplan=${writePlan({ ...(pending.length === notes.length ? plan : route(graph, pending)), tags: pending.map(({ tag }) => tag) })}\n`);
    yield* append(dispatch.GITHUB_STEP_SUMMARY, [`### Release ${commit}`, '', ...notes.map(({ tag }) => `- \`${tag}\``), ''].join('\n'));
});

const dispatch = Effect.gen(function* () {
    const inputs = readDispatch(env);
    const resumed = Option.liftPredicate(yield* git('rev-parse', 'HEAD'), (head) => head !== inputs.GITHUB_SHA);
    const notes = yield* Option.match(resumed, { onNone: () => version(), onSome: (commit) => recover(commit, inputs) });
    yield* Array.match(notes, {
        onEmpty: () => append(inputs.GITHUB_STEP_SUMMARY, 'Nx selected no project version changes.\n'),
        onNonEmpty: (changed) => deliver(changed, inputs, resumed),
    });
});

runMain((DRY_RUN === 'true' ? Effect.promise(() => release({ ...selection, dryRun: true, skipPublish: true })) : dispatch).pipe(Effect.provide(layer)));
