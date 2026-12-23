import assert from 'node:assert/strict';
import process from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync, type ExecutorContext, workspaceRoot } from '@nx/devkit';
import { readNxJsonFromDisk } from '@nx/devkit/internal';
import { Reach } from '@rasm/nx/reach';
import { Release } from '@rasm/nx/release';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { release, releaseChangelog, releaseVersion } from 'nx/release';

// --- [VALUES] --------------------------------------------------------------------------

const { PROJECTS, SPECIFIER, PREID, FIRST_RELEASE, DRY_RUN } = process.env;
const options = { ...(SPECIFIER && { specifier: SPECIFIER }), ...(PREID && { preid: PREID }), ...(FIRST_RELEASE === 'true' && { firstRelease: true }) };
const stage = { stageChanges: true, gitCommit: false, gitTag: false, gitPush: false };

// --- [TYPES] ---------------------------------------------------------------------------

const NoteSchema = Schema.Struct({ project: Schema.NonEmptyString, tag: Schema.NonEmptyString, prerelease: Schema.Boolean, contents: Schema.String });
type Note = typeof NoteSchema.Type;
const noteJson = Schema.fromJsonString(NoteSchema);

const DispatchSchema = Schema.Struct(Struct.Record(['GITHUB_SHA', 'GITHUB_REF', 'GITHUB_RUN_ID', 'GITHUB_OUTPUT'], Schema.NonEmptyString));
type Dispatch = typeof DispatchSchema.Type;
type Context = Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'root'>;
type Delivery = Effect.Success<ReturnType<typeof Release.deliveries>>[number];

const Draft = Schema.Struct({ tagName: Schema.NonEmptyString, isDraft: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CODECS]

const readNote = Schema.decodeSync(noteJson);
const writeNote = Schema.encodeSync(noteJson);
const readDispatch = Schema.decodeUnknownSync(DispatchSchema);
const writeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const readEngines = Schema.decodeUnknownSync(Schema.Struct({ engines: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }));
const readDraft = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ data: Schema.Struct({ repository: Schema.Struct({ release: Schema.NullOr(Draft) }) }) })));

// --- [COMMANDS]

const command = (program: 'git' | 'gh', args: readonly string[], input?: string) => run([program, ...args], { stdin: Stream.fromIterable(Array.fromNullishOr(input)).pipe(Stream.encodeText), stderr: 'inherit' }).pipe(Effect.map(({ stdout }) => stdout.trimEnd()));
const git = (...args: readonly string[]) => command('git', args);
const output = (file: string, values: Readonly<Record<string, unknown>>) =>
    FileSystem.FileSystem.use((fs) =>
        fs.writeFileString(
            file,
            Record.toEntries(values)
                .map(([name, value]) => `${name}=${Predicate.isString(value) ? value : writeJson(value)}\n`)
                .join(''),
            { flag: 'a' },
        ),
    );

// --- [RELEASES]

const version = Effect.fnUntraced(function* (projects: string[]) {
    assert.equal(yield* git('diff', '--cached', '--name-only'), '', 'The release index already contains staged changes');
    const { projectsVersionData, releaseGraph } = yield* Effect.promise(() => releaseVersion({ projects, ...options, ...stage }));
    const { projectChangelogs = {} } = yield* Effect.promise(() => releaseChangelog({ ...stage, ...(FIRST_RELEASE === 'true' && { firstRelease: true }), releaseGraph, versionData: projectsVersionData, createRelease: false, forceChangelogGeneration: true }));
    const notes = Record.toEntries(projectsVersionData)
        .filter(([, { newVersion, dockerVersion }]) => Predicate.isNotNullish(newVersion ?? dockerVersion))
        .map(([project, { newVersion, dockerVersion }]): Note => {
            const entry = projectChangelogs[project];
            assert.ok(entry && [newVersion, dockerVersion].includes(entry.releaseVersion.rawVersion), `Nx returned missing or mismatched release notes for ${project}`);
            return { project, tag: entry.releaseVersion.gitTag, prerelease: entry.releaseVersion.isPrerelease, contents: entry.contents };
        });
    assert.equal(Record.keys(projectChangelogs).length, notes.length, 'Nx returned unexpected release notes');
    assert.equal(new Set(notes.map(Struct.get('tag'))).size, notes.length, 'Nx returned duplicate release tags');
    assert.equal((yield* git('diff', '--cached', '--name-only')) !== '', notes.length > 0, 'Staged version changes and Nx release notes disagree');
    return notes;
});

const recover = Effect.fnUntraced(function* (commit: string, { GITHUB_SHA, GITHUB_RUN_ID }: Dispatch) {
    const [base, [runId, listed, ...extra]] = yield* Effect.all([git('merge-base', GITHUB_SHA, commit), git('show', '-s', '--format=%(trailers:key=Actions-Run,valueonly,separator=%00)%n%(trailers:key=Actions-Tags,valueonly,separator=%00)', commit).pipe(Effect.map((text) => text.split('\n')))]);
    assert.ok(base === GITHUB_SHA && runId === GITHUB_RUN_ID && listed && extra.length === 0, 'Release commit does not match this dispatch');
    const tags = listed.split(' ');
    assert.ok(tags.every((tag) => tag.length > 0 && !tag.includes('\0')) && new Set(tags).size === tags.length, 'Invalid or duplicate tags in the release commit');
    const notes = (yield* git('for-each-ref', '--format=%(refname:strip=2)%00%(*objectname)%00%(contents:subject)', ...tags.map((tag) => `refs/tags/${tag}`))).split('\n').map((line) => {
        const [tag, target, body] = line.split('\0');
        assert.ok(tag && target === commit && body, `${tag ?? 'Missing tag'} does not identify the release commit`);
        const note = readNote(body);
        assert.equal(note.tag, tag, 'Release notes identify a different tag');
        return note;
    });
    assert.deepEqual(new Set(notes.map(Struct.get('tag'))), new Set(tags), 'Missing annotated release tags');
    assert.equal(new Set(notes.map(Struct.get('project'))).size, notes.length, 'Duplicate projects in the tagged release');
    return notes;
});

const tagRelease = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph }: Context, notes: Array.NonEmptyReadonlyArray<Note>, { GITHUB_REF, GITHUB_SHA, GITHUB_RUN_ID }: Dispatch) {
    const tags = notes.map(Struct.get('tag'));
    const commitMessage = nxJsonConfiguration.release?.git?.commitMessage;
    assert.ok(Predicate.isString(commitMessage) && commitMessage.length > 0, 'Nx release must declare a commit message');
    yield* git('commit', '-m', commitMessage, '-m', `Actions-Run: ${GITHUB_RUN_ID}\nActions-Tags: ${tags.join(' ')}`);
    yield* command('gh', ['auth', 'setup-git']);
    yield* git('fetch', '--no-tags', 'origin', GITHUB_REF);
    const head = yield* git('rev-parse', 'FETCH_HEAD');
    const roots = Reach.from(notes.map(Struct.get('project')), (project) => (projectGraph.dependencies[project] ?? []).map(Struct.get('target'))).flatMap((project) => Array.fromNullishOr(projectGraph.nodes[project]?.data.root));
    const moved = yield* git('diff', '--name-only', GITHUB_SHA, head, '--', ...roots);
    assert.equal(moved, '', `Release sources changed on ${GITHUB_REF} after ${GITHUB_SHA}`);
    const [tree, message] = yield* Effect.all([git('merge-tree', '--write-tree', head, 'HEAD'), git('show', '-s', '--format=%B', 'HEAD')]);
    const commit = yield* command('git', ['commit-tree', tree, '-p', head, '-F', '-'], message);
    yield* Effect.forEach(notes, (note) => command('git', ['tag', '--annotate', '--cleanup=verbatim', '--file=-', '--', note.tag, commit], writeNote(note)), { discard: true });
    yield* git('push', '--atomic', `--force-with-lease=${GITHUB_REF}:${head}`, 'origin', `${commit}:${GITHUB_REF}`, ...tags.map((tag) => `refs/tags/${tag}`));
    return commit;
});

const ensureDraft = Effect.fnUntraced(function* ({ tag, prerelease, contents }: Note) {
    const { release: existing } = readDraft(
        yield* command('gh', ['api', 'graphql', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${tag}`, '-f', `query=query($owner: String!, $name: String!, $tag: String!) { repository(owner: $owner, name: $name) { release(tagName: $tag) { ${Struct.keys(Draft.fields).join(' ')} } } }`]),
    ).data.repository;
    assert.ok(existing === null || existing.tagName === tag, `GitHub returned a different release for ${tag}`);
    return yield* Option.fromNullishOr(existing).pipe(Option.match({ onSome: ({ isDraft }) => Effect.succeed(isDraft), onNone: () => command('gh', ['release', 'create', '--verify-tag', '--draft', `--prerelease=${prerelease}`, '--title', tag, '--notes-file=-', '--', tag], contents).pipe(Effect.as(true)) }));
});

// --- [DELIVERY]

const runsHere = ({ platforms }: Delivery) => platforms.some((platform) => platform === process.platform);

const admit = Effect.fnUntraced(function* (context: Context, deliveries: readonly Delivery[], projects: readonly string[]) {
    const selected = deliveries.filter(({ project }) => projects.includes(project));
    const elsewhere = selected.filter(Predicate.not(runsHere)).map(({ project, platforms }) => `${project} on ${platforms.join(' or ')}`);
    assert.equal(elsewhere.length, 0, `Release these projects with nx release where their delivery runs: ${elsewhere.join(', ')}`);
    const awaited = Array.difference(Array.dedupe(selected.flatMap(Struct.get('after'))), projects);
    const unreleased = yield* Effect.filter(awaited, (project) => Effect.map(Release.latestTag(context, project), Option.isNone), { concurrency: 4 });
    assert.equal(unreleased.length, 0, `Publishing waits on projects with no release: ${unreleased.join(', ')}`);
});

const planJobs = ({ projectGraph }: Context, deliveries: readonly Delivery[], drafts: readonly Note[]) => {
    const rows = drafts.flatMap(({ project, tag }) => deliveries.filter((delivery) => delivery.project === project).map((delivery) => ({ ...delivery, tag, ...readEngines(projectGraph.nodes[project]?.data.metadata ?? {}) })));
    const [plugins, packages] = Array.partition(rows, (row) => Result.liftPredicate(row, ({ engines }) => engines.length > 0, () => row));
    const list = (members: readonly Pick<Delivery, 'project'>[]) => members.map(Struct.get('project')).join(',');
    const engines = Array.groupBy(
        plugins.flatMap(({ engines: named, project }) => named.map((engine) => ({ engine, project }))),
        Struct.get('engine'),
    );
    return {
        ...(packages.some(({ targets }) => targets.length > 0) && {
            deliver: { ...Record.map({ attach: 'attach', publish: 'nx-release-publish' }, (target) => list(packages.filter(({ targets }) => targets.includes(target)))), credentials: Array.dedupe(packages.flatMap(Struct.get('credentials'))), technologies: Array.dedupe(packages.flatMap(Struct.get('technologies'))) },
        }),
        ...(plugins.length > 0 && { unreal: Record.collect(engines, (engine, members) => ({ engine, projects: list(members) })) }),
        ...(rows.length > 0 && { releases: rows.map(({ project, tag, targets, engines: named }) => ({ project, tag, targets, job: named.length > 0 ? 'unreal' : 'deliver' })) }),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preview = Effect.fnUntraced(function* (context: Context, deliveries: readonly Delivery[], projects: string[], { GITHUB_OUTPUT }: Dispatch) {
    const { projectsVersionData } = yield* Effect.promise(() => release({ projects, ...options, dryRun: true, skipPublish: true }));
    const versions = Record.toEntries(projectsVersionData)
        .map(([project, { currentVersion, newVersion, dockerVersion }]) => ({ project, current: currentVersion, next: newVersion ?? dockerVersion }))
        .filter(({ next }) => Predicate.isNotNullish(next));
    yield* admit(context, deliveries, versions.map(Struct.get('project')));
    yield* output(GITHUB_OUTPUT, { versions });
});

const publish = Effect.fnUntraced(function* (context: Context, deliveries: readonly Delivery[], projects: string[], dispatch: Dispatch) {
    const resumed = Option.liftPredicate(yield* git('rev-parse', 'HEAD'), (head) => head !== dispatch.GITHUB_SHA);
    const notes = yield* resumed.pipe(Option.match({ onNone: () => version(projects), onSome: (commit) => recover(commit, dispatch) }));
    yield* admit(context, deliveries, notes.map(Struct.get('project')));
    yield* Array.match(notes, {
        onEmpty: () => Effect.void,
        onNonEmpty: Effect.fnUntraced(function* (changed) {
            const commit = yield* resumed.pipe(Option.match({ onSome: Effect.succeed, onNone: () => tagRelease(context, changed, dispatch) }));
            yield* output(dispatch.GITHUB_OUTPUT, { commit, ...planJobs(context, deliveries, yield* Effect.filter(changed, ensureDraft, { concurrency: 4 })) });
        }),
    });
});

const main = Effect.gen(function* () {
    const context = { nxJsonConfiguration: readNxJsonFromDisk(), projectGraph: yield* Effect.promise(() => createProjectGraphAsync()), root: workspaceRoot };
    const { groups } = yield* Release.config(context);
    const deliveries = yield* Release.deliveries(context.projectGraph, Array.dedupe(Record.values(groups).flatMap(Struct.get('projects'))));
    const projects = PROJECTS?.match(/[^\s,]+/gv) ?? deliveries.filter(runsHere).map(Struct.get('project'));
    yield* (DRY_RUN === 'false' ? publish : preview)(context, deliveries, projects, readDispatch(process.env));
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(main.pipe(Effect.provide(layer)));
