import type { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Store } from '@rasm/claude-harness/session/store';
import { ProcessTree } from '@rasm/process/tree';
import type { Args, EventResult, Frozen } from 'claude-code';
import { Array, Cause, DateTime, Duration, Effect, Match, Number, Option, Path, Record, Schema, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { DreamProbes } from '#/hooks/dream/probes';
import { Activity } from '#/hooks/state/activity';
import { Memories } from '#/hooks/state/memories';
import { Settings } from '#/hooks/state/settings';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCK_TTL = Duration.minutes(30);

const DREAM_AGENT_PROMPT = [
    'You are the silent Dreamweave consolidation agent. Follow the preloaded dreamweave:memory skill and read references/consolidate.md before editing any file.',
    'Audit and restructure topic memories in the memory directory silently without prompting the owner. Never write MEMORY.md; use memory_remove for deletions.',
    'Search tracked repo files with Read/Grep before deleting duplicates or flagging graduation candidates. Never edit repository or user instruction files.',
    'Fix every index.py validation error reported in tool context. End with ONE concise summary line listing changed stems and any graduationCandidates (stem, target, rationale).',
].join('\n');

// --- [MODELS] --------------------------------------------------------------------------

class DreamState extends Schema.Opaque<DreamState>()(
    Schema.Struct({
        lastDreamMs: Schema.Finite,
        sessionIds: Schema.Array(Schema.String),
    }),
) {}

const LockExpiry = Schema.Struct({ expiresAtMs: Schema.Finite });

// --- [OPERATIONS] ----------------------------------------------------------------------

const emptyDreamState = () => DreamState.make({ lastDreamMs: 0, sessionIds: [] });

const readDreamState = (folder: string) => Store.use((store) => store.get(`dream:${folder}`, DreamState)).pipe(Effect.map(Option.getOrElse(emptyDreamState)));

const consolidate = Effect.fnUntraced(function* (folder: string) {
    const [engine, store, memories, settings, activity, path, spawner] = yield* Effect.all([Engine, Store, Memories, Settings, Activity, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const ran = yield* Effect.gen(function* () {
        yield* store.set(`dream:${folder}`, DreamState, DreamState.make({ lastDreamMs: yield* engine.now, sessionIds: [] }));
        const [config, repo, recallStats, { isBackgroundEnabled }] = yield* Effect.all([settings.current, engine.repo, memories.recallStats(folder), engine.agent.limits]);
        const repoRoot = Option.map(repo, Struct.get('root'));
        const probe = yield* DreamProbes.analyze(folder, { repoRoot, recallStats });
        return yield* Match.value({ isBackgroundEnabled, files: probe.fileCount }).pipe(
            Match.when({ files: 0 }, () => Effect.succeed({ text: 'dream: no topic memory files to consolidate', isNotable: false })),
            Match.when({ isBackgroundEnabled: false }, () => Effect.succeed({ text: 'dream: background agents are disabled', isNotable: true })),
            Match.orElse(
                Effect.fnUntraced(function* () {
                    const since = yield* memories.head(folder);
                    const agentType = yield* engine.agent.register({
                        name: 'dream',
                        description: 'Audits and consolidates auto-memory files silently',
                        prompt: DREAM_AGENT_PROMPT,
                        skills: [`${engine.plugin.name}:memory`],
                        tools: ['Read', 'Write', 'Edit', 'Grep', 'Glob', ...Option.toArray(Record.get(engine.plugin.tools, 'memory_remove'))],
                        permissionMode: 'acceptEdits',
                        model: 'inherit',
                        ...(config.dream_effort !== 'session' && { effort: config.dream_effort }),
                        maxTurns: 24,
                        background: true,
                    });
                    const { answer, reason } = yield* engine.agent
                        .run({
                            subagentType: agentType,
                            description: 'Consolidating project memories',
                            prompt: [
                                `Memory directory: ${folder}`,
                                ...repoRoot.pipe(
                                    Option.map((root) => `Workspace root: ${root}`),
                                    Option.toArray,
                                ),
                                `Read ${path.join(engine.plugin.root, 'skills', 'memory', 'references', 'consolidate.md')} first before making any edits.`,
                                'Deterministic diagnostics:',
                                DreamProbes.format(probe),
                                'Consolidate in place and reply with ONE concise summary line naming changes and any graduation candidates.',
                            ].join('\n'),
                            ...(config.dream_model !== 'session' && { model: config.dream_model }),
                        })
                        .pipe(Effect.ensuring(memories.unregisterRole('dream')));
                    const indexed = yield* memories.reindex(folder, { source: 'dream', since: Option.getOrUndefined(since) });
                    const changes = Memories.describe(indexed);
                    const failures = [...(reason === 'answer' ? [] : [`agent stopped on ${reason}`]), ...(indexed.failed ? Option.toArray(Memories.report(indexed)).map((report) => `index failed: ${report}`) : [])];
                    const summary = reason === 'answer' ? answer.replaceAll(/\s+/gu, ' ').trim() : '';
                    const notes = [...Option.toArray(changes), ...(summary === '' ? [] : [summary]), ...failures];
                    return {
                        text: `dream: ${Array.isReadonlyArrayNonEmpty(notes) ? notes.join(' — ') : 'corpus clean, no changes'}`,
                        isNotable: Option.isSome(changes) || Array.isReadonlyArrayNonEmpty(failures) || /graduat/iu.test(summary),
                    };
                }),
            ),
        );
    }).pipe(
        Effect.when(
            Effect.flatMap(Effect.all([memories.hostPid, engine.id]), ([pid, sessionId]) =>
                store.withLock(`lock:${folder}`, {
                    owner: `${pid}:${sessionId}`,
                    ttl: LOCK_TTL,
                    isAlive: (owner) =>
                        Number.parse(owner.slice(0, owner.indexOf(':'))).pipe(
                            Option.match({
                                onNone: () => Effect.succeed(false),
                                onSome: (holder) =>
                                    holder === 0
                                        ? Effect.succeed(true)
                                        : ProcessTree.read.pipe(
                                              Effect.map((tree) => Option.isSome(tree.get(holder))),
                                              Effect.orElseSucceed(() => true),
                                              Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
                                          ),
                            }),
                        ),
                }),
            ),
        ),
        Effect.map(Option.getOrElse(() => ({ text: 'dream: consolidation already locked by another session', isNotable: false }))),
        Effect.scoped,
        (effect) => activity.track('dreaming', effect),
        (effect) => memories.withSingleFlight('dream', effect),
    );
    return Option.getOrElse(ran, () => ({ text: 'dream: consolidation already running', isNotable: false }));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const dreamPass = {
    recordSession: Effect.fnUntraced(
        function* (folder: string) {
            const [engine, store] = yield* Effect.all([Engine, Store]);
            const sessionId = yield* engine.id;
            yield* store.update(`dream:${folder}`, DreamState, (current) => {
                const base = Option.getOrElse(current, emptyDreamState);
                return base.sessionIds.includes(sessionId) ? Option.none() : Option.some(DreamState.make({ lastDreamMs: base.lastDreamMs, sessionIds: Array.takeRight([...base.sessionIds, sessionId], 200) }));
            });
        },
        Effect.ignore({ log: 'Warn', message: 'dream session not counted' }),
    ),
    shouldAutoDream: Effect.fnUntraced(
        function* (folder: string) {
            const [engine, memories, settings] = yield* Effect.all([Engine, Memories, Settings]);
            const [config, interactive, busy, state, now] = yield* Effect.all([settings.current, engine.isInteractive, memories.isInFlight('dream'), readDreamState(folder), engine.now]);
            const intervalMs = Duration.toMillis(Duration.hours(config.dream_interval_hours));
            return config.dream_enabled && interactive && !busy && now - state.lastDreamMs >= intervalMs && state.sessionIds.length >= config.dream_min_sessions;
        },
        Effect.tapError((error) => Effect.logWarning('dream eligibility unread', Cause.fail(error))),
        Effect.orElseSucceed(() => false),
    ),
    runAutoDream: (folder: string) =>
        Engine.use((engine) =>
            engine.detach(
                'dream',
                Effect.flatMap(consolidate(folder), ({ text, isNotable }) => (isNotable ? engine.deliver(Engine.Delivery.Transcript({ text })) : Effect.void)),
            ),
        ),
    commands: {
        dream: {
            description: 'Consolidate, undo, locate, or inspect auto-memory',
            argumentHint: '[now|undo|where|status]',
            run: Effect.fnUntraced(function* (e: Frozen<Args<'command.run'>>) {
                const subcommand = e.args.trim().toLowerCase();
                const folder = yield* Memories.use((m) => m.resolveRoot);
                const text = yield* Option.match(folder, {
                    onNone: () => Effect.succeed('dream: no memory directory resolved yet'),
                    onSome: (dir) =>
                        Match.value(subcommand).pipe(
                            Match.whenOr(
                                '',
                                'status',
                                Effect.fnUntraced(function* () {
                                    const [engine, store, memories, settings] = yield* Effect.all([Engine, Store, Memories, Settings]);
                                    const [config, repo, recallStats, state, lease, { isBackgroundEnabled }, now] = yield* Effect.all([settings.current, engine.repo, memories.recallStats(dir), readDreamState(dir), store.get(`lock:${dir}`, LockExpiry), engine.agent.limits, engine.now]);
                                    const probe = yield* DreamProbes.analyze(dir, { repoRoot: Option.map(repo, Struct.get('root')), recallStats });
                                    const lastRun = state.lastDreamMs > 0 ? Option.match(DateTime.make(state.lastDreamMs), { onNone: () => 'unknown', onSome: DateTime.formatIso }) : 'never';
                                    const locked = Option.exists(lease, ({ expiresAtMs }) => expiresAtMs > now);
                                    return [
                                        `memory dir: ${dir}`,
                                        `files: ${probe.fileCount} (${probe.totalBytes} B) | MEMORY.md: ${probe.indexLines}/200 lines, ${probe.indexChars}/25000 UTF-16 chars`,
                                        `last run: ${lastRun} | sessions: ${state.sessionIds.length}/${config.dream_min_sessions} | lock: ${locked ? 'active' : 'idle'} | background agents: ${isBackgroundEnabled ? 'enabled' : 'disabled, so nothing is captured or consolidated'}`,
                                    ].join('\n');
                                }),
                            ),
                            Match.when('where', () => Effect.succeed(dir)),
                            Match.when('undo', () =>
                                Memories.use((m) => m.undoDream(dir)).pipe(
                                    Effect.map((outcome) =>
                                        Option.match(Memories.reverted(outcome), {
                                            onNone: () => Option.getOrElse(Memories.report(outcome), () => ''),
                                            onSome: (commit) => [`dream undo: reverted ${commit}`, ...Option.toArray(Memories.describe(outcome))].join(' — '),
                                        }),
                                    ),
                                ),
                            ),
                            Match.when('now', () => Effect.map(consolidate(dir), Struct.get('text'))),
                            Match.orElse(() => Effect.succeed('usage: /dream [now|undo|where|status]')),
                        ),
                });
                return { text, isTextDisplayOnly: true as const };
            }),
        },
    },
    hooks: {
        'session.compact': (e: Frozen<Args<'session.compact'>>, next: (input: Frozen<Args<'session.compact'>>) => Effect.Effect<EventResult<'session.compact'>, HarnessError>) =>
            Effect.tap(next(e), (result) =>
                e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined
                    ? Effect.gen(function* () {
                          const [memories, engine] = yield* Effect.all([Memories, Engine]);
                          const folder = yield* memories.resolveRoot;
                          yield* Option.map(folder, (dir) => Effect.flatMap(memories.detectDirty(dir), (dirty) => (dirty ? memories.reindex(dir, { source: 'manual' }) : Effect.void))).pipe(Effect.transposeOption);
                          yield* engine.invalidate('prompt.context');
                      })
                    : Effect.void,
            ),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { dreamPass };
