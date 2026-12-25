import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import type { PluginOptions } from 'claude-code';
import { Array, ByteSize, Cause, Clock, Config, Context, Duration, Effect, Layer, Match, Number, Option, Path, Schema, Semaphore, Struct } from 'effect';
import { Activity } from '#/hooks/activity';
import { MemoryFolder } from '#/hooks/memory-folder';
import { MemoryIndex } from '#/hooks/memory-index';
import { Recall } from '#/hooks/recall';

// --- [TYPES] ---------------------------------------------------------------------------

const Dreams = Schema.Struct({ lastDreamMs: Schema.Finite, sessionIds: Schema.Array(Schema.String) });

class Consolidation extends Context.Service<Consolidation>()('@rasm/dreamweave/hooks/consolidation', {
    make: Effect.gen(function* () {
        const settings = yield* Config.all({ isEnabled: Config.Boolean('dream_enabled'), hours: Config.Finite('dream_interval_hours'), sessions: Config.Finite('dream_min_sessions') });
        const [engine, store, activity, folders, index, recall, path, flight] = yield* Effect.all([Engine, Store, Activity, MemoryFolder, MemoryIndex, Recall, Path.Path, Semaphore.make(1)]);
        const plainResult = (text: string, isNotable = false) => ({ line: [`dream: ${text}`], isNotable });
        const rewrite = Effect.fnUntraced(function* (folder: string, files: Effect.Success<ReturnType<typeof folders.topics>>) {
            const repo = Option.map(Option.fromNullishOr(yield* engine.session.repo()), Struct.get('root'));
            const [{ report }, unreadStems] = yield* Effect.all([index.check(folder, repo), recall.unread(folder)], { concurrency: 'unbounded' });
            const prompt = [
                `Memory directory: ${folder}`,
                ...Option.toArray(repo).map((root) => `Workspace root: ${root}`),
                `Read ${path.join(engine.plugin.root, 'skills', 'memory', 'references', 'consolidate.md')} first before making any edits.`,
                'Deterministic diagnostics:',
                `Corpus: ${files.length} topic files (${ByteSize.format(ByteSize.bytes(Number.sumAll(files.map(Struct.get('size')))))})`,
                ...Option.toArray(report),
                ...(Array.isReadonlyArrayEmpty(unreadStems) ? [] : [`Unrecalled stems (0 recalls): ${unreadStems.join(', ')}`]),
                'Consolidate in place and reply with ONE concise summary line naming changed and deleted stems.',
            ].join('\n');
            const { answer, faults, summary } = yield* index.runAgent(folder, 'dream', { description: 'Consolidating project memories', prompt });
            const notes = [...Option.toArray(summary), ...[answer.replaceAll(/\s+/gv, ' ').trim(), ...faults].filter((note) => note !== '').map(Array.of)];
            return { line: ['dream: ', ...Option.getOrElse(Activity.join(notes, ' — '), () => ['corpus clean, no changes'])], isNotable: Option.isSome(summary) || Array.isReadonlyArrayNonEmpty(faults) };
        });
        const consolidate = Effect.fnUntraced(function* (folder: string) {
            yield* store.set(`dream:${folder}`, Dreams, { lastDreamMs: yield* Clock.currentTimeMillis, sessionIds: [] });
            const [files, { isBackgroundEnabled }] = yield* Effect.all([folders.topics(folder), engine.agent.limits()]);
            return yield* Match.value({ files: files.length, isBackgroundEnabled }).pipe(
                Match.when({ files: 0 }, () => Effect.succeed(plainResult('no topic memory files to consolidate'))),
                Match.when({ isBackgroundEnabled: false }, () => Effect.succeed(plainResult('background agents are disabled', true))),
                Match.orElse(() => rewrite(folder, files)),
            );
        });
        const run = Effect.fnUntraced(
            function* (folder: string) {
                yield* activity.track('dreaming');
                const isHeld = yield* store.lock(`lock:${folder}`, { owner: yield* engine.session.id(), ttl: Duration.minutes(2) });
                return yield* isHeld ? consolidate(folder) : Effect.succeed(plainResult('consolidation already locked by another session'));
            },
            Effect.scoped,
            Semaphore.withPermitsIfAvailable(flight, 1),
            Effect.map(Option.getOrElse(() => plainResult('consolidation already running'))),
        );
        return {
            run,
            runInBackground: (folder: string) =>
                engine.session.waitUntil(
                    Effect.flatMap(run(folder), ({ line, isNotable }) => (isNotable ? activity.notice(line) : Effect.void)),
                    { label: 'dream' },
                ),
            countSession: (folder: string) =>
                Effect.flatMap(engine.session.id(), (session) =>
                    store.update(`dream:${folder}`, Dreams, (dreams) => {
                        const { lastDreamMs, sessionIds } = Option.getOrElse(dreams, () => ({ lastDreamMs: 0, sessionIds: Array.empty<string>() }));
                        return sessionIds.includes(session) ? Option.none() : Option.some({ lastDreamMs, sessionIds: Array.takeRight([...sessionIds, session], settings.sessions) });
                    }),
                ).pipe(Effect.when(index.hasChanged), Effect.ignore({ log: 'Warn', message: 'dream session not counted' })),
            isDue: (folder: string) =>
                Effect.all([engine.session.surfaces(), store.get(`dream:${folder}`, Dreams), Clock.currentTimeMillis]).pipe(
                    Effect.map(([surfaces, dreams, now]) => settings.isEnabled && Array.isReadonlyArrayNonEmpty(surfaces) && Option.exists(dreams, ({ lastDreamMs, sessionIds }) => sessionIds.length >= settings.sessions && now - lastDreamMs >= Duration.toMillis(Duration.hours(settings.hours)))),
                    Effect.tapError((error) => Effect.logWarning('dream eligibility unread', Cause.fail(error))),
                    Effect.orElseSucceed(() => false),
                ),
        };
    }),
}) {
    static readonly agent = (options: PluginOptions) => ({
        ...MemoryIndex.agent(options['dream_model'], options['dream_effort']),
        maxTurns: 24,
        description: 'Audits and consolidates auto-memory files silently',
        prompt: [
            'You are the silent Dreamweave consolidation agent. Follow the preloaded dreamweave:memory skill and read references/consolidate.md before editing any file.',
            'Audit and restructure topic memories in the memory directory silently without prompting the owner. Never write MEMORY.md; use memory_remove for deletions.',
            'Keep only traps and mistakes as the skill defines them, and delete every other memory with memory_remove. Search tracked repo files with Read/Grep and delete memories that repeat them. Never edit an instruction file.',
            'Fix every index.py validation error reported in tool context. End with ONE concise summary line listing changed and deleted stems.',
        ].join('\n'),
    });
    static readonly layer = Layer.provide(Layer.effect(this, this.make), [Activity.layer, MemoryFolder.layer, MemoryIndex.layer, Recall.layer]);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Consolidation };
