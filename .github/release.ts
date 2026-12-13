import assert from 'node:assert/strict';
import { join } from 'node:path';
import { argv, env } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync, readCachedProjectGraph, type ProjectGraph } from '@nx/devkit';
import { expandDependencyConfigSyntaxSugar, normalizeTargetDependencyWithStringProjects, readNxJsonFromDisk } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, PathFilter, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { release, releaseChangelog, releaseVersion } from 'nx/release';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { isGlobPattern } from 'nx/src/utils/globs';

// --- [MODELS] ----------------------------------------------------------------------------

class Note extends Schema.Opaque<Note>()(Schema.Struct({ project: Schema.NonEmptyString, tag: Schema.NonEmptyString, prerelease: Schema.Boolean, contents: Schema.String })) {}

class Dispatch extends Schema.Opaque<Dispatch>()(Schema.Struct(Struct.Record(['GITHUB_SHA', 'GITHUB_REF', 'GITHUB_RUN_ID', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY'], Schema.NonEmptyString))) {}

const noteJson = Schema.fromJsonString(Note);
const readNote = Schema.decodeUnknownSync(noteJson);
const writeNote = Schema.encodeSync(noteJson);
const readDispatch = Schema.decodeUnknownSync(Dispatch);
const readNames = Schema.decodeUnknownSync(Schema.NonEmptyArray(Schema.NonEmptyString));
const readRetention = Schema.decodeUnknownSync(Schema.Struct({ ...Struct.Record(['RELEASE_PAYLOAD', 'RUNNER_TEMP'], Schema.NonEmptyString), PACK_OUTPUTS: Schema.NonEmptyString.pipe(Schema.NonEmptyArray, Schema.fromJsonString) }));
const readCredentials = Schema.decodeUnknownSync(Schema.Struct({ credentials: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) }));
const readDraft = Schema.decodeUnknownSync(
    Schema.fromJsonString(
        Schema.Struct({
            data: Schema.Struct({ repository: Schema.Struct({ release: Schema.NullOr(Schema.Struct({ tagName: Schema.NonEmptyString, isDraft: Schema.Boolean })) }) }),
        }),
    ),
);

// --- [OPERATIONS] ------------------------------------------------------------------------

const command = (program: 'git' | 'gh' | 'tar', args: readonly string[], input: string | readonly string[] = []) => run([program, ...args], { stdin: Stream.fromIterable(Array.ensure(input)).pipe(Stream.encodeText), stderr: 'inherit' }).pipe(Effect.map(({ stdout }) => stdout.trimEnd()));
const git = (...args: readonly string[]) => command('git', args);
const append = (file: string, contents: string) => FileSystem.FileSystem.use((fs) => fs.writeFileString(file, contents, { flag: 'a' }));

const { PROJECTS, SPECIFIER, DRY_RUN } = env;
const selection = { projects: PROJECTS?.match(/[^,\s]+/gu) ?? [], ...(SPECIFIER && { specifier: SPECIFIER }) };
const stage = { stageChanges: true, gitCommit: false, gitTag: false, gitPush: false };

const version = Effect.fnUntraced(function* () {
    assert.equal(yield* git('diff', '--cached', '--name-only'), '', 'The release index already contains staged changes');
    const { projectsVersionData, releaseGraph } = yield* Effect.promise(() => releaseVersion({ ...selection, ...stage }));
    const { projectChangelogs = {} } = yield* Effect.promise(() => releaseChangelog({ ...stage, releaseGraph, versionData: projectsVersionData, createRelease: false, forceChangelogGeneration: true }));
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
    const [parent, runId, listed, ...extra] = (yield* git('show', '-s', '--format=%P%n%(trailers:key=Actions-Run,valueonly,separator=%00)%n%(trailers:key=Actions-Tags,valueonly,separator=%00)', commit)).split('\n');
    assert.ok(parent === GITHUB_SHA && runId === GITHUB_RUN_ID && listed && extra.length === 0, 'Release commit does not match this dispatch');
    const tags = listed.split(' ');
    assert.ok(tags.every((tag) => tag.length > 0 && !tag.includes('\0')) && new Set(tags).size === tags.length, 'Invalid or duplicate tags in the release commit');
    const entries = yield* git('for-each-ref', '--format=%(refname:strip=2)%00%(*objectname)%00%(contents:subject)', ...tags.map((tag) => `refs/tags/${tag}`));
    const notes = entries.split('\n').map((line) => {
        const [tag, target, body] = line.split('\0');
        assert.ok(tag && target === commit && body, `${tag ?? 'Missing tag'} does not identify the release commit`);
        const note = readNote(body);
        assert.equal(note.tag, tag, 'Release notes identify a different tag');
        return note;
    });
    assert.deepEqual(new Set(notes.map(({ tag }) => tag)), new Set(tags), 'Missing annotated release tags');
    assert.equal(new Set(notes.map(({ project }) => project)).size, notes.length, 'Duplicate projects in the sealed release');
    return notes;
});

const seal = Effect.fnUntraced(function* (notes: Array.NonEmptyReadonlyArray<Note>, { GITHUB_REF, GITHUB_SHA, GITHUB_RUN_ID }: Dispatch) {
    const tags = notes.map(({ tag }) => tag);
    const commitMessage = readNxJsonFromDisk().release?.git?.commitMessage;
    assert.ok(Schema.is(Schema.NonEmptyString)(commitMessage), 'Nx release must declare a commit message');
    yield* git('commit', '-m', commitMessage, '-m', `Actions-Run: ${GITHUB_RUN_ID}\nActions-Tags: ${tags.join(' ')}`);
    yield* Effect.forEach(notes, (note) => command('git', ['tag', '--annotate', '--cleanup=verbatim', '--file=-', '--', note.tag], writeNote(note)), { discard: true });
    yield* command('gh', ['auth', 'setup-git']);
    yield* git('push', '--atomic', `--force-with-lease=${GITHUB_REF}:${GITHUB_SHA}`, 'origin', `HEAD:${GITHUB_REF}`, ...tags.map((tag) => `refs/tags/${tag}`));
    return yield* git('rev-parse', 'HEAD');
});

const ensureDraft = Effect.fnUntraced(function* ({ tag, prerelease, contents }: Note) {
    const query = 'query($owner: String!, $name: String!, $tag: String!) { repository(owner: $owner, name: $name) { release(tagName: $tag) { tagName isDraft } } }';
    const { release: existing } = readDraft(yield* command('gh', ['api', 'graphql', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${tag}`, '-f', `query=${query}`])).data.repository;
    assert.ok(existing === null || existing.tagName === tag, `GitHub returned a different release for ${tag}`);
    return yield* Option.match(Option.fromNullishOr(existing), {
        onSome: ({ isDraft }) => Effect.succeed(isDraft),
        onNone: () => command('gh', ['release', 'create', '--verify-tag', '--draft', `--prerelease=${prerelease}`, '--title', tag, '--notes-file=-', '--', tag], contents).pipe(Effect.as(true)),
    });
});

const deliveryTargets = { attach: 'attach', publish: 'nx-release-publish' } as const;
const lanes = { unreal: 'unreal', chrome: 'browser' } as const;
const signs = (technology: string) => technology === 'swift' || technology === 'xcode';
const stageReleasePayload = Effect.gen(function* () {
    const { PACK_OUTPUTS, RELEASE_PAYLOAD, RUNNER_TEMP } = readRetention(env);
    const fs = yield* FileSystem.FileSystem;
    const paths = Array.dedupe((yield* Effect.forEach(PACK_OUTPUTS, (pattern) => fs.glob(PathFilter.select(pattern, { dot: true })).pipe(Effect.tap((files) => Effect.sync(() => assert.ok(files.length > 0, `Release package is missing for ${pattern}`)))))).flat());
    yield* command(
        'tar',
        ['-cf', join(RUNNER_TEMP, RELEASE_PAYLOAD), '--null', '-T', '-'],
        paths.map((path) => `${path}\0`),
    );
});

const route = (graph: ProjectGraph, notes: readonly Note[]) => {
    const rows = notes.map(({ project, tag }) => {
        const node = graph.nodes[project];
        assert.ok(node, `Release project ${project} is missing from the Nx graph`);
        const { metadata, targets = {} } = node.data;
        const technologies = metadata?.technologies ?? [];
        const attach = targets[deliveryTargets.attach];
        const publish = targets[deliveryTargets.publish];
        const lane = Array.findFirst(Record.keys(lanes), (technology) => technologies.includes(technology)).pipe(
            Option.map((technology) => lanes[technology]),
            Option.getOrElse(() => 'deliver' as const),
        );
        assert.ok(lane !== 'unreal' || (attach && !publish), `No Unreal attachment plan for ${project}`);
        const pack = targets['pack']?.metadata?.technologies ?? [];
        const notarize = pack.some(signs);
        return { project, tag, attach, publish, metadata, lane, notarize, retain: notarize || pack.includes('blender') };
    });
    const { browser = [], deliver = [], unreal = [] } = Object.groupBy(rows, ({ lane }) => lane);
    const scheduled = deliver.filter(({ attach, publish }) => attach || publish);
    const { retained = [], regular = [] } = Object.groupBy(scheduled, ({ retain }) => (retain ? 'retained' : 'regular'));
    const { tasks, dependencies, continuousDependencies } = createTaskGraph(graph, {}, scheduled.map(Struct.get('project')), Object.values(deliveryTargets), 'release', {});
    const planned = Record.values(tasks);
    const packs = new Map(planned.filter(({ target }) => target.target === 'pack').map(({ target, outputs }) => [target.project, outputs] as const));
    const retainedOutputs = retained.flatMap(({ project, attach, publish }) => {
        assert.ok(
            [attach, publish].every((target) => target === undefined || (target.dependsOn?.length === 1 && target.dependsOn[0] === 'pack')),
            `Retained delivery targets for ${project} must consume only its pack target`,
        );
        const outputs = packs.get(project);
        assert.ok(outputs?.length && outputs.every((path) => path.startsWith('.artifacts/')), `Missing or invalid retained package outputs for ${project}`);
        return outputs;
    });
    const destinations = (members: typeof rows) => Record.map(deliveryTargets, (_, target) => members.filter((row) => row[target]).map(Struct.get('project')).join(','));
    const native = new Set(
        planned.flatMap(({ target, id }) => {
            const { dependsOn = [], metadata } = graph.nodes[target.project]?.data.targets?.[target.target] ?? {};
            const plannedTargets = Map.groupBy([target, ...[...(dependencies[id] ?? []), ...(continuousDependencies[id] ?? [])].flatMap(({ id: dependency }) => Array.fromNullishOr(tasks[dependency]?.target))], Struct.get('target'));
            const missing = dependsOn.flatMap((entry) => {
                const { projects = [], target: name } = normalizeTargetDependencyWithStringProjects(expandDependencyConfigSyntaxSugar(entry, graph, target.project));
                const available = new Set(plannedTargets.get(name)?.map(Struct.get('project')));
                // Nx owns open queries. Check literal pairs before project matching can drop a member.
                return isGlobPattern(name) || projects.some((project) => project.startsWith('!')) ? [] : projects.filter((project) => !project.includes(':') && !isGlobPattern(project) && !available.has(project)).map((project) => `${project}:${name}`);
            });
            assert.equal(missing.length, 0, `Missing required Nx tasks for ${id}: ${missing.join(', ')}`);
            return metadata?.technologies ?? [];
        }),
    );
    const publishers = Array.dedupe(deliver.flatMap(({ publish }) => publish?.metadata?.technologies ?? []));
    const credentials = Array.dedupe(
        planned
            .filter(({ target: { target } }) => target === deliveryTargets.publish || target.startsWith(`${deliveryTargets.publish}--`))
            .flatMap(({ target: { project, target, configuration } }) => {
                const { configurations, options } = graph.nodes[project]?.data.targets?.[target] ?? {};
                return readCredentials({ ...options, ...configurations?.[configuration ?? ''] }).credentials ?? [];
            }),
    );
    const engines = Object.groupBy(
        unreal.flatMap(({ metadata, project }) => readNames(metadata?.['engines']).map((engine) => ({ engine, project }))),
        ({ engine }) => engine,
    );
    return {
        browser: destinations(browser),
        deliver: {
            ...destinations(regular),
            retained: { ...destinations(retained), projects: retained.map(Struct.get('project')).join(','), outputs: retainedOutputs, notarize: retained.some(Struct.get('notarize')) },
            cmake: native.has('cpp'),
            codesign: native.values().some(signs),
            publishers,
            credentials,
        },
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
    const plan = Option.isNone(resumed) ? route(graph, notes) : undefined;
    const commit = yield* Option.match(resumed, { onSome: Effect.succeed, onNone: () => seal(notes, dispatch) });
    const pending = yield* Effect.filter(notes, ensureDraft, { concurrency: 4 });
    const delivery = pending.length === notes.length && plan ? plan : route(graph, pending);
    yield* Effect.all([
        append(dispatch.GITHUB_OUTPUT, `commit=${commit}\nplan=${JSON.stringify({ ...delivery, tags: pending.map(({ tag }) => tag) })}\n`),
        append(dispatch.GITHUB_STEP_SUMMARY, [`### Release ${commit}`, '', ...notes.map(({ tag }) => `- \`${tag}\``), ''].join('\n')),
    ], { concurrency: 'unbounded', discard: true });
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

const operation = argv.at(2);
assert.ok(operation === undefined || operation === 'stage-payload', `Unknown release operation ${operation}`);
const versionRelease = DRY_RUN === 'false' ? dispatch : Effect.promise(() => release({ ...selection, dryRun: true, skipPublish: true }));
runMain((operation === 'stage-payload' ? stageReleasePayload : versionRelease).pipe(Effect.provide(layer)));
