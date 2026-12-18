import assert from 'node:assert/strict';
import process from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync, readCachedProjectGraph, type ProjectGraph, type TargetConfiguration } from '@nx/devkit';
import { expandDependencyConfigSyntaxSugar, normalizeTargetDependencyWithStringProjects, readNxJsonFromDisk } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Match, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { release, releaseChangelog, releaseVersion } from 'nx/release';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { isGlobPattern } from 'nx/src/utils/globs';

// --- [MODELS] --------------------------------------------------------------------------

const NoteSchema = Schema.Struct({ project: Schema.NonEmptyString, tag: Schema.NonEmptyString, prerelease: Schema.Boolean, contents: Schema.String });
const DispatchSchema = Schema.Struct(Struct.Record(['GITHUB_SHA', 'GITHUB_REF', 'GITHUB_RUN_ID', 'GITHUB_OUTPUT'], Schema.NonEmptyString));

type Note = typeof NoteSchema.Type;
type Dispatch = typeof DispatchSchema.Type;

const noteJson = Schema.fromJsonString(NoteSchema);
const readNote = Schema.decodeSync(noteJson);
const writeNote = Schema.encodeSync(noteJson);
const readDispatch = Schema.decodeUnknownSync(DispatchSchema);
const writeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const readNames = Schema.decodeUnknownSync(Schema.NonEmptyArray(Schema.NonEmptyString));
const readCredentials = Schema.decodeUnknownSync(Schema.Struct({ credentials: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) }));
const readBrowserPublish = Schema.decodeUnknownOption(Schema.Struct({ deployTarget: Schema.NonEmptyString }));
const readWheelPack = Schema.decodeUnknownOption(Schema.Struct({ wheelStore: Schema.NonEmptyString }));
const readDraft = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ data: Schema.Struct({ repository: Schema.Struct({ release: Schema.NullOr(Schema.Struct({ tagName: Schema.NonEmptyString, isDraft: Schema.Boolean })) }) }) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const { PROJECTS, SPECIFIER, PREID, FIRST_RELEASE, DRY_RUN } = process.env;
const selection = { projects: PROJECTS?.match(/[^\s,]+/gv) ?? [], ...(SPECIFIER && { specifier: SPECIFIER }), ...(PREID && { preid: PREID }), ...(FIRST_RELEASE === 'true' && { firstRelease: true }) };
const stage = { stageChanges: true, gitCommit: false, gitTag: false, gitPush: false };
const publishTargets = { attach: 'attach', publish: 'nx-release-publish' } as const;

const hasInput = (target: TargetConfiguration | undefined, name: string) => target?.inputs?.includes(name) === true;

const version = Effect.fnUntraced(function* () {
    assert.equal(yield* git('diff', '--cached', '--name-only'), '', 'The release index already contains staged changes');
    const { projectsVersionData, releaseGraph } = yield* Effect.promise(() => releaseVersion({ ...selection, ...stage }));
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

const closure = (graph: ProjectGraph, pending: readonly string[], held: ReadonlySet<string>): ReadonlySet<string> =>
    Array.match(Array.dedupe(pending.filter((project) => !held.has(project) && project in graph.nodes)), {
        onEmpty: () => held,
        onNonEmpty: (fresh) =>
            closure(
                graph,
                fresh.flatMap((project) => (graph.dependencies[project] ?? []).map(Struct.get('target'))),
                new Set([...held, ...fresh]),
            ),
    });

const tagRelease = Effect.fnUntraced(function* (graph: ProjectGraph, notes: Array.NonEmptyReadonlyArray<Note>, { GITHUB_REF, GITHUB_SHA, GITHUB_RUN_ID }: Dispatch) {
    const tags = notes.map(Struct.get('tag'));
    const commitMessage = readNxJsonFromDisk().release?.git?.commitMessage;
    assert.ok(Predicate.isString(commitMessage) && commitMessage.length > 0, 'Nx release must declare a commit message');
    yield* git('commit', '-m', commitMessage, '-m', `Actions-Run: ${GITHUB_RUN_ID}\nActions-Tags: ${tags.join(' ')}`);
    yield* command('gh', ['auth', 'setup-git']);
    yield* git('fetch', '--no-tags', 'origin', GITHUB_REF);
    const head = yield* git('rev-parse', 'FETCH_HEAD');
    const roots = [...closure(graph, notes.map(Struct.get('project')), new Set())].flatMap((project) => Array.fromNullishOr(graph.nodes[project]?.data.root));
    const moved = yield* git('diff', '--name-only', GITHUB_SHA, head, '--', ...roots);
    assert.equal(moved, '', `Release sources changed on ${GITHUB_REF} after ${GITHUB_SHA}`);
    const [tree, message] = yield* Effect.all([git('merge-tree', '--write-tree', head, 'HEAD'), git('show', '-s', '--format=%B', 'HEAD')]);
    const commit = yield* command('git', ['commit-tree', tree, '-p', head, '-F', '-'], message);
    yield* Effect.forEach(notes, (note) => command('git', ['tag', '--annotate', '--cleanup=verbatim', '--file=-', '--', note.tag, commit], writeNote(note)), { discard: true });
    yield* git('push', '--atomic', `--force-with-lease=${GITHUB_REF}:${head}`, 'origin', `${commit}:${GITHUB_REF}`, ...tags.map((tag) => `refs/tags/${tag}`));
    return commit;
});

const ensureDraft = Effect.fnUntraced(function* ({ tag, prerelease, contents }: Note) {
    const query = 'query($owner: String!, $name: String!, $tag: String!) { repository(owner: $owner, name: $name) { release(tagName: $tag) { tagName isDraft } } }';
    const { release: existing } = readDraft(yield* command('gh', ['api', 'graphql', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${tag}`, '-f', `query=${query}`])).data.repository;
    assert.ok(existing === null || existing.tagName === tag, `GitHub returned a different release for ${tag}`);
    return yield* Option.fromNullishOr(existing).pipe(Option.match({ onSome: ({ isDraft }) => Effect.succeed(isDraft), onNone: () => command('gh', ['release', 'create', '--verify-tag', '--draft', `--prerelease=${prerelease}`, '--title', tag, '--notes-file=-', '--', tag], contents).pipe(Effect.as(true)) }));
});

const selectJobs = (graph: ProjectGraph, notes: readonly Note[]) => {
    const rows = notes.map(({ project, tag }) => {
        const node = graph.nodes[project];
        assert.ok(node, `Release project ${project} is missing from the Nx graph`);
        const { metadata, targets = {} } = node.data;
        const { [publishTargets.attach]: attach, [publishTargets.publish]: publish, pack } = targets;
        const job = Match.value({ engines: Predicate.isNotUndefined(metadata?.['engines']), browser: Option.isSome(readBrowserPublish(publish?.options)) }).pipe(
            Match.when({ engines: true }, () => 'unreal' as const),
            Match.when({ browser: true }, () => 'browser' as const),
            Match.orElse(() => 'packages' as const),
        );
        assert.ok(job !== 'unreal' || (attach !== undefined && publish === undefined), `No Unreal attachment plan for ${project}`);
        const notarize = hasInput(pack, 'xcode');
        const retain = notarize || Option.isSome(readWheelPack(pack?.options)) || pack?.metadata?.['retain'] === true;
        return { project, tag, attach, publish, metadata, job, notarize, retain };
    });
    const { browser = [], packages = [], unreal = [] } = Object.groupBy(rows, Struct.get('job'));
    const scheduled = packages.filter(({ attach, publish }) => attach !== undefined || publish !== undefined);
    const { retained = [], regular = [] } = Object.groupBy(scheduled, ({ retain }) => (retain ? 'retained' : 'regular'));
    const { tasks, dependencies, continuousDependencies } = createTaskGraph(graph, {}, scheduled.map(Struct.get('project')), Record.values(publishTargets), 'release', {});
    const planned = Record.values(tasks);
    const packs = new Map(planned.filter(({ target }) => target.target === 'pack').map(({ target, outputs }) => [target.project, outputs] as const));
    const retainedOutputs = retained.flatMap(({ project, attach, publish }) => {
        assert.ok(
            [attach, publish].every((target) => target === undefined || (target.dependsOn?.length === 1 && target.dependsOn[0] === 'pack')),
            `Retained publish targets for ${project} must consume only its pack target`,
        );
        const outputs = packs.get(project);
        assert.ok(outputs?.length && outputs.every((path) => path.startsWith('.artifacts/')), `Missing or invalid retained package outputs for ${project}`);
        return outputs;
    });
    const projectsByTarget = (members: typeof rows) =>
        Record.map(publishTargets, (_, target) =>
            members
                .filter((row) => row[target])
                .map(Struct.get('project'))
                .join(','),
        );
    const declaredPlanned = planned.map(({ target, id }) => {
        const declared = graph.nodes[target.project]?.data.targets?.[target.target];
        const dependsOn = declared?.dependsOn ?? [];
        const plannedTargets = Map.groupBy([target, ...[...(dependencies[id] ?? []), ...(continuousDependencies[id] ?? [])].flatMap(({ id: dependency }) => Array.fromNullishOr(tasks[dependency]?.target))], Struct.get('target'));
        const missing = dependsOn.flatMap((entry) => {
            const { projects = [], target: name } = normalizeTargetDependencyWithStringProjects(expandDependencyConfigSyntaxSugar(entry, graph, target.project));
            const available = new Set(plannedTargets.get(name)?.map(Struct.get('project')));
            return isGlobPattern(name) || projects.some((project) => project.startsWith('!')) ? [] : projects.filter((project) => !project.includes(':') && !isGlobPattern(project) && !available.has(project)).map((project) => `${project}:${name}`);
        });
        assert.equal(missing.length, 0, `Missing required Nx tasks for ${id}: ${missing.join(', ')}`);
        return declared;
    });
    const credentials = Array.dedupe(
        planned
            .filter(({ target: { target } }) => target === publishTargets.publish || target.startsWith(`${publishTargets.publish}--`))
            .flatMap(({ target: { project, target, configuration } }) => {
                const declared = graph.nodes[project]?.data.targets?.[target];
                return readCredentials({ ...declared?.options, ...declared?.configurations?.[configuration ?? ''] }).credentials ?? [];
            }),
    );
    const engines = Object.groupBy(
        unreal.flatMap(({ metadata, project }) => readNames(metadata?.['engines']).map((engine) => ({ engine, project }))),
        Struct.get('engine'),
    );
    const cmake = declaredPlanned.some((declared) => declared?.executor?.endsWith(':cmake') === true || declared?.dependsOn?.some((dep) => dep === 'configure' || (Predicate.isObject(dep) && 'target' in dep && dep.target === 'configure')) === true);
    const codesign = declaredPlanned.some((declared) => hasInput(declared, 'xcode'));
    return {
        ...(browser.length > 0 && { browser: projectsByTarget(browser) }),
        ...(scheduled.length > 0 && {
            packages: {
                ...projectsByTarget(regular),
                retained: { ...projectsByTarget(retained), projects: retained.map(Struct.get('project')).join(','), outputs: retainedOutputs, notarize: retained.some(Struct.get('notarize')) },
                cmake,
                codesign,
                darwin: cmake || codesign || scheduled.some(({ metadata }) => Array.isArray(metadata?.['platforms']) && metadata['platforms'].includes('darwin') && !metadata['platforms'].includes('linux')),
                oidc: { nuget: credentials.includes('NUGET_API_KEY'), crates: credentials.includes('CARGO_REGISTRY_TOKEN') },
                credentials,
            },
        }),
        ...(unreal.length > 0 && { unreal: Record.toEntries(engines).map(([engine, members = []]) => ({ engine, projects: members.map(Struct.get('project')).join(',') })) }),
        ...(rows.length > 0 && { releases: rows.map(({ project, tag, job, attach, publish, retain }) => ({ project, tag, job, attach: attach !== undefined, publish: publish !== undefined, retained: retain })) }),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const loadGraph = () => Effect.promise(() => createProjectGraphAsync());
const prepare = Effect.fnUntraced(function* (notes: Array.NonEmptyReadonlyArray<Note>, dispatch: Dispatch, resumed: Option.Option<string>) {
    const graph = yield* resumed.pipe(Option.match({ onSome: loadGraph, onNone: () => Result.try(readCachedProjectGraph).pipe(Result.match({ onSuccess: Effect.succeed, onFailure: loadGraph })) }));
    const commit = yield* resumed.pipe(Option.match({ onSome: Effect.succeed, onNone: () => Effect.sync(() => selectJobs(graph, notes)).pipe(Effect.andThen(tagRelease(graph, notes, dispatch))) }));
    const pending = yield* Effect.filter(notes, ensureDraft, { concurrency: 4 });
    yield* output(dispatch.GITHUB_OUTPUT, { commit, ...selectJobs(graph, pending) });
});

const preview = Effect.fnUntraced(function* ({ GITHUB_OUTPUT }: Dispatch) {
    const { projectsVersionData } = yield* Effect.promise(() => release({ ...selection, dryRun: true, skipPublish: true }));
    const versions = Record.toEntries(projectsVersionData)
        .map(([project, { currentVersion, newVersion, dockerVersion }]) => ({ project, current: currentVersion, next: newVersion ?? dockerVersion }))
        .filter(({ next }) => Predicate.isNotNullish(next));
    yield* output(GITHUB_OUTPUT, { versions });
});

const dispatch = Effect.fnUntraced(function* (inputs: Dispatch) {
    const resumed = Option.liftPredicate(yield* git('rev-parse', 'HEAD'), (head) => head !== inputs.GITHUB_SHA);
    const notes = yield* resumed.pipe(Option.match({ onNone: () => version(), onSome: (commit) => recover(commit, inputs) }));
    yield* Array.match(notes, { onEmpty: () => Effect.void, onNonEmpty: (changed) => prepare(changed, inputs, resumed) });
});

runMain((DRY_RUN === 'false' ? dispatch : preview)(readDispatch(process.env)).pipe(Effect.provide(layer)));
