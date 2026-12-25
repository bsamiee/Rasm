import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import type { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { Array, Cause, Clock, Config, Context, Duration, Effect, type FileSystem, Layer, Match, Option, Path, Schema, Semaphore, Struct } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { Activity } from '#/hooks/activity';
import { diagnose } from '#/hooks/diagnostics';
import { MemoryFolder } from '#/hooks/memory-folder';
import { MemoryIndex } from '#/hooks/memory-index';
import { Recall } from '#/hooks/recall';
import type { Settings } from '#/hooks/settings';

// --- [TYPES] ---------------------------------------------------------------------------

const Dreams = Schema.Struct({ lastDreamMs: Schema.Finite, sessionIds: Schema.Array(Schema.String) });
const Owner = Schema.TemplateLiteralParser([Schema.FiniteFromString, ':', Schema.String]);

class Consolidation extends Context.Service<Consolidation>()('@rasm/dreamweave/hooks/consolidation', {
    make: Effect.fnUntraced(function* ({ dream_enabled, dream_interval_hours, dream_min_sessions }: Settings) {
        const [engine, store, activity, index, recall, path, flight] = yield* Effect.all([Engine, Store, Activity, MemoryIndex, Recall, Path.Path, Semaphore.make(1)]);
        const context = yield* Effect.context<ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | MemoryFolder | MemoryIndex | Path.Path | ProcessTable>();
        const quiet = (text: string, isNotable = false) => ({ line: [`dream: ${text}`], isNotable });
        const isAlive = (owner: string) =>
            Option.match(decodeOwner(owner), {
                onNone: () => Effect.succeed(false),
                onSome: ([pid]) =>
                    ProcessTree.read.pipe(
                        Effect.map((tree) => Option.isSome(tree.get(pid))),
                        Effect.orElseSucceed(() => true),
                        Effect.provideContext(context),
                    ),
            });
        const consolidate = Effect.fnUntraced(function* (folder: string) {
            const lastDreamMs = yield* Clock.currentTimeMillis;
            yield* store.set(`dream:${folder}`, Dreams, { lastDreamMs, sessionIds: [] });
            const [repo, unread, { isBackgroundEnabled }] = yield* Effect.all([Effect.map(engine.session.repo, Option.map(Struct.get('root'))), recall.unread(folder), engine.agent.limits]);
            const { files, text } = yield* diagnose(folder, repo, unread).pipe(Effect.provideContext(context));
            const prompt = [
                `Memory directory: ${folder}`,
                ...Option.toArray(repo).map((root) => `Workspace root: ${root}`),
                `Read ${path.join(engine.plugin.root, 'skills', 'memory', 'references', 'consolidate.md')} first before making any edits.`,
                'Deterministic diagnostics:',
                text,
                'Consolidate in place and reply with ONE concise summary line naming changed and deleted stems.',
            ].join('\n');
            const pass = Effect.map(index.assign(folder, 'dream', { description: 'Consolidating project memories', prompt }), ({ answer, faults, summary }) => {
                const said = answer.replaceAll(/\s+/gv, ' ').trim();
                const notes = Activity.join([...Option.toArray(summary), ...[said, ...faults].filter((note) => note !== '').map(Array.of)], ' — ');
                return { line: ['dream: ', ...Option.getOrElse(notes, () => ['corpus clean, no changes'])], isNotable: Option.isSome(summary) || Array.isReadonlyArrayNonEmpty(faults) };
            });
            return yield* Match.value({ files, isBackgroundEnabled }).pipe(
                Match.when({ files: 0 }, () => Effect.succeed(quiet('no topic memory files to consolidate'))),
                Match.when({ isBackgroundEnabled: false }, () => Effect.succeed(quiet('background agents are disabled', true))),
                Match.orElse(() => pass),
            );
        });
        const run = Effect.fnUntraced(
            function* (folder: string) {
                yield* activity.track('dreaming');
                const [pid, session] = yield* Effect.all([Config.Int('CLAUDE_PID'), engine.session.id]);
                const isHeld = yield* store.lock(`lock:${folder}`, { owner: `${pid}:${session}`, ttl: Duration.minutes(30), isAlive });
                return yield* isHeld ? consolidate(folder) : Effect.succeed(quiet('consolidation already locked by another session'));
            },
            Effect.scoped,
            Semaphore.withPermitsIfAvailable(flight, 1),
            Effect.map(Option.getOrElse(() => quiet('consolidation already running'))),
        );
        return {
            run,
            detach: (folder: string) =>
                engine.session.waitUntil(
                    'dream',
                    Effect.flatMap(run(folder), ({ line, isNotable }) => (isNotable ? activity.notice(line) : Effect.void)),
                ),
            count: (folder: string) =>
                Effect.flatMap(engine.session.id, (session) =>
                    store.update(`dream:${folder}`, Dreams, (held) => {
                        const { lastDreamMs, sessionIds } = Option.getOrElse(held, () => ({ lastDreamMs: 0, sessionIds: Array.empty<string>() }));
                        return sessionIds.includes(session) ? Option.none() : Option.some({ lastDreamMs, sessionIds: Array.takeRight([...sessionIds, session], 200) });
                    }),
                ).pipe(Effect.when(index.hasChanged), Effect.ignore({ log: 'Warn', message: 'dream session not counted' })),
            isDue: (folder: string) =>
                Effect.all([engine.session.surfaces, store.get(`dream:${folder}`, Dreams), Clock.currentTimeMillis]).pipe(
                    Effect.map(([surfaces, held, now]) => dream_enabled && Array.isReadonlyArrayNonEmpty(surfaces) && Option.exists(held, ({ lastDreamMs, sessionIds }) => sessionIds.length >= dream_min_sessions && now - lastDreamMs >= Duration.toMillis(Duration.hours(dream_interval_hours)))),
                    Effect.tapError((error) => Effect.logWarning('dream eligibility unread', Cause.fail(error))),
                    Effect.orElseSucceed(() => false),
                ),
        };
    }),
}) {
    static readonly agent = ({ dream_model, dream_effort }: Settings) => ({
        ...MemoryIndex.agent(dream_model, dream_effort),
        maxTurns: 24,
        description: 'Audits and consolidates auto-memory files silently',
        prompt: [
            'You are the silent Dreamweave consolidation agent. Follow the preloaded dreamweave:memory skill and read references/consolidate.md before editing any file.',
            'Audit and restructure topic memories in the memory directory silently without prompting the owner. Never write MEMORY.md; use memory_remove for deletions.',
            'Keep only traps and mistakes as the skill defines them, and delete every other memory with memory_remove. Search tracked repo files with Read/Grep and delete memories that repeat them. Never edit an instruction file.',
            'Fix every index.py validation error reported in tool context. End with ONE concise summary line listing changed and deleted stems.',
        ].join('\n'),
    });
    static readonly layer = (settings: Settings) => Layer.provide(Layer.effect(Consolidation, Consolidation.make(settings)), [Activity.layer, MemoryFolder.layer, MemoryIndex.layer, Recall.layer]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOwner = Schema.decodeUnknownOption(Owner);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Consolidation };
