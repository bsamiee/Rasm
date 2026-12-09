import type { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Store } from '@rasm/claude-harness/session/store';
import type { Args, EventResult, Frozen } from 'claude-code';
import { Array, DateTime, Duration, Effect, Match, Option, Path, Record, Schema, Struct } from 'effect';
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
    'Verify tracked repo files with Read/Grep before deleting duplicates or flagging graduation candidates. Never edit repository or user instruction files.',
    'Fix every index.py validation error reported in tool context. End with ONE concise summary line listing changed stems and any graduationCandidates (stem, target, rationale).',
].join('\n');

// --- [MODELS] --------------------------------------------------------------------------

class DreamState extends Schema.Opaque<DreamState>()(
    Schema.Struct({
        lastDreamMs: Schema.Finite,
        sessionIds: Schema.Array(Schema.String),
    }),
) {}

class LeaseInfo extends Schema.Opaque<LeaseInfo>()(
    Schema.Struct({
        owner: Schema.String,
        expiresAtMs: Schema.Finite,
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const emptyDreamState = () => DreamState.make({ lastDreamMs: 0, sessionIds: [] });

const readDreamState = (folder: string) => Store.use((store) => store.get(`dream:${folder}`, DreamState)).pipe(Effect.map(Option.getOrElse(emptyDreamState)), Effect.orElseSucceed(emptyDreamState));

const recordSession = Effect.fnUntraced(function* (folder: string) {
    const [engine, store] = yield* Effect.all([Engine, Store]);
    const sessionId = yield* engine.id.pipe(Effect.orElseSucceed(() => ''));
    yield* Effect.when(
        store
            .update(`dream:${folder}`, DreamState, (current) => {
                const base = Option.getOrElse(current, emptyDreamState);
                return base.sessionIds.includes(sessionId) ? Option.none() : Option.some(DreamState.make({ lastDreamMs: base.lastDreamMs, sessionIds: Array.takeRight([...base.sessionIds, sessionId], 200) }));
            })
            .pipe(Effect.ignore),
        Effect.succeed(sessionId !== ''),
    );
});

const shouldAutoDream = Effect.fnUntraced(function* (folder: string) {
    const [engine, memories, settings] = yield* Effect.all([Engine, Memories, Settings]);
    const [config, interactive, busy, state, now] = yield* Effect.all([settings.current, engine.isInteractive.pipe(Effect.orElseSucceed(() => false)), memories.isInFlight('dream'), readDreamState(folder), engine.now.pipe(Effect.orElseSucceed(() => 0))]);
    const intervalMs = Duration.toMillis(Duration.hours(config.dream_interval_hours));
    return config.dream_enabled && interactive && !busy && now - state.lastDreamMs >= intervalMs && state.sessionIds.length >= config.dream_min_sessions;
});

const runConsolidation = Effect.fnUntraced(function* (folder: string, mode: 'auto' | 'manual') {
    const [engine, store, memories, settings, activity, path, spawner] = yield* Effect.all([Engine, Store, Memories, Settings, Activity, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const ran = yield* memories.withSingleFlight(
        'dream',
        activity.track(
            'dreaming',
            Effect.scoped(
                Effect.gen(function* () {
                    const [pid, sessionId] = yield* Effect.all([memories.hostPid, engine.id.pipe(Effect.orElseSucceed(() => 'session'))]);
                    const acquired = yield* store
                        .withLock(`lock:${folder}`, {
                            owner: `${pid}:${sessionId}`,
                            ttl: LOCK_TTL,
                            isAlive: (owner) => DreamProbes.isPidAlive(owner).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner)),
                        })
                        .pipe(Effect.orElseSucceed(() => false));
                    return yield* acquired
                        ? Effect.gen(function* () {
                              const [config, repo, recalls] = yield* Effect.all([settings.current, engine.repo.pipe(Effect.orElseSucceed(Option.none)), memories.recallStats(folder)]);
                              const repoRoot = Option.map(repo, Struct.get('root'));
                              const probe = yield* DreamProbes.analyze(folder, { repoRoot, recallStats: recalls });
                              const { isBackgroundEnabled } = yield* engine.agent.limits.pipe(Effect.orElseSucceed(() => ({ isBackgroundEnabled: false })));
                              return yield* Match.value({ files: probe.fileCount, background: isBackgroundEnabled }).pipe(
                                  Match.when({ files: 0 }, () => Effect.flatMap(engine.now.pipe(Effect.orElseSucceed(() => 0)), (now) => store.set(`dream:${folder}`, DreamState, DreamState.make({ lastDreamMs: now, sessionIds: [] })).pipe(Effect.ignore)).pipe(Effect.as('dream: no topic memory files to consolidate'))),
                                  Match.when({ background: false }, () => Effect.succeed('dream: background agents are disabled')),
                                  Match.orElse(
                                      Effect.fnUntraced(function* () {
                                          const before = yield* memories.listSnapshot(folder);
                                          const tools = ['Read', 'Write', 'Edit', 'Grep', 'Glob', ...Option.toArray(Record.get(engine.plugin.tools, 'memory_remove'))];
                                          const agentType = yield* engine.agent.register({
                                              name: 'dream',
                                              description: 'Audits and consolidates auto-memory files silently',
                                              prompt: DREAM_AGENT_PROMPT,
                                              skills: [`${engine.plugin.name}:memory`],
                                              tools,
                                              permissionMode: 'acceptEdits',
                                              model: 'inherit',
                                              ...(config.dream_effort === 'session' ? {} : { effort: config.dream_effort }),
                                              maxTurns: 24,
                                              background: true,
                                          });
                                          const consolidatePath = path.join(engine.plugin.root, 'skills', 'memory', 'references', 'consolidate.md');
                                          const outcome = yield* engine.agent
                                              .run({
                                                  subagentType: agentType,
                                                  description: 'Consolidating project memories',
                                                  prompt: [
                                                      `Memory directory: ${folder}`,
                                                      ...repoRoot.pipe(
                                                          Option.map((root) => `Workspace root: ${root}`),
                                                          Option.toArray,
                                                      ),
                                                      `Read ${consolidatePath} first before making any edits.`,
                                                      'Deterministic diagnostics:',
                                                      DreamProbes.format(probe),
                                                      'Consolidate in place and reply with ONE concise summary line naming changes and any graduation candidates.',
                                                  ].join('\n'),
                                                  ...(config.dream_model === 'session' ? {} : { model: config.dream_model }),
                                              })
                                              .pipe(Effect.ensuring(memories.unregisterRole('dream')));
                                          const dirty = yield* memories.detectDirty(folder);
                                          yield* Effect.when(memories.reindex(folder, { source: 'dream' }), Effect.succeed(dirty));
                                          const changed = Memories.changedStems(before, yield* memories.listSnapshot(folder));
                                          const now = yield* engine.now.pipe(Effect.orElseSucceed(() => 0));
                                          yield* store.set(`dream:${folder}`, DreamState, DreamState.make({ lastDreamMs: now, sessionIds: [] })).pipe(Effect.ignore);
                                          const note = outcome.answer.replaceAll(/\s+/gu, ' ').trim();
                                          const hasGraduation = /graduat/iu.test(note);
                                          const summary = Match.value({ hasChanges: Array.isReadonlyArrayNonEmpty(changed), hasNote: note !== '' }).pipe(
                                              Match.when({ hasChanges: true, hasNote: true }, () => `dream: ${changed.length} changed (${changed.join(', ')}) — ${note}`),
                                              Match.when({ hasChanges: true, hasNote: false }, () => `dream: ${changed.length} changed (${changed.join(', ')})`),
                                              Match.when({ hasChanges: false, hasNote: true }, () => `dream: ${note}`),
                                              Match.orElse(() => 'dream: corpus clean, no changes'),
                                          );
                                          yield* Effect.when(engine.deliver(Engine.Delivery.Transcript({ text: summary })), Effect.succeed(mode === 'auto' && (Array.isReadonlyArrayNonEmpty(changed) || hasGraduation)));
                                          return summary;
                                      }),
                                  ),
                              );
                          })
                        : Effect.succeed('dream: consolidation already locked by another session');
                }),
            ),
        ),
    );
    return Option.getOrElse(ran, () => 'dream: consolidation already running');
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const dreamPass = {
    recordSession,
    shouldAutoDream,
    runAutoDream: (folder: string) => Engine.use((engine) => engine.detach('dream-pass', runConsolidation(folder, 'auto').pipe(Effect.catchCause((cause) => Effect.logDebug('auto-dream skipped after error', cause))))),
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
                                    const [config, repo, recalls, state, lease, now] = yield* Effect.all([
                                        settings.current,
                                        engine.repo.pipe(Effect.orElseSucceed(Option.none)),
                                        memories.recallStats(dir),
                                        readDreamState(dir),
                                        store.get(`lock:${dir}`, LeaseInfo).pipe(Effect.orElseSucceed(Option.none)),
                                        engine.now.pipe(Effect.orElseSucceed(() => 0)),
                                    ]);
                                    const probe = yield* DreamProbes.analyze(dir, { repoRoot: Option.map(repo, Struct.get('root')), recallStats: recalls });
                                    const lastDream = state.lastDreamMs > 0 ? Option.match(DateTime.make(state.lastDreamMs), { onNone: () => 'unknown', onSome: DateTime.formatIso }) : 'never';
                                    const locked = Option.exists(lease, ({ expiresAtMs }) => expiresAtMs > now);
                                    return [
                                        `memory dir: ${dir}`,
                                        `files: ${probe.fileCount} (${probe.totalBytes} B) | MEMORY.md: ${probe.indexLines}/200 lines, ${probe.indexChars}/25000 UTF-16 chars`,
                                        `last dream: ${lastDream} | sessions: ${state.sessionIds.length}/${config.dream_min_sessions} | lock: ${locked ? 'active' : 'idle'}`,
                                    ].join('\n');
                                }),
                            ),
                            Match.when('where', () => Effect.succeed(dir)),
                            Match.when('undo', () => Memories.use((m) => m.undoDream(dir)).pipe(Effect.map(({ report }) => (report === '' ? 'dream: nothing to undo' : report)))),
                            Match.when('now', () => runConsolidation(dir, 'manual').pipe(Effect.catchCause((cause) => Effect.logWarning('/dream now failed', cause).pipe(Effect.as('dream: consolidation failed'))))),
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
                Effect.when(
                    Effect.gen(function* () {
                        const [memories, engine] = yield* Effect.all([Memories, Engine]);
                        const folder = yield* memories.resolveRoot;
                        yield* Option.map(folder, (dir) => Effect.flatMap(memories.detectDirty(dir), (dirty) => Effect.when(memories.reindex(dir, { source: 'manual' }), Effect.succeed(dirty)))).pipe(Effect.transposeOption);
                        yield* engine.invalidate('prompt.context');
                    }),
                    Effect.succeed(e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined),
                ),
            ),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { dreamPass };
