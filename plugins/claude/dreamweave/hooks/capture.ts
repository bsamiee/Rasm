import { Engine } from '@rasm/claude-mods/session/engine';
import { EngineLanguageModel } from '@rasm/claude-mods/session/language-model';
import { Array, Context, Effect, Layer, Option, Ref, Schema, Semaphore } from 'effect';
import { LanguageModel } from 'effect/ai';
import { Activity } from '#/hooks/activity';
import { MemoryIndex } from '#/hooks/memory-index';
import type { Settings } from '#/hooks/settings';

// --- [VALUES] --------------------------------------------------------------------------

const JUDGE = [
    'Read ONLY the latest turn. Save a memory only for one of these, seen in this turn:',
    '- trap: a tool, compiler, package, or host behaved against its docs or against what the agent expected, with the fix that worked',
    '- mistake: the agent did something that broke work, with what broke and what to do instead',
    "Never save owner wishes, preferences, taste, designs, plans, or decisions; pointers to files, folders, runbooks, or accounts; anything CLAUDE.md, AGENTS.md, a skill, a tracked file, or a lint config already says; status, progress, or one run's output; guesses; or facts about another repository.",
    'When in doubt, leave facts empty.',
    'List in candidateStems the MEMORY.md stems that already cover the subject.',
].join('\n');

// --- [TYPES] ---------------------------------------------------------------------------

const Verdict = Schema.Struct({ facts: Schema.Array(Schema.Struct({ kind: Schema.Literals(['trap', 'mistake']), claim: Schema.NonEmptyString, evidence: Schema.NonEmptyString, expiry: Schema.NonEmptyString })), candidateStems: Schema.Array(Schema.String) });

class Capture extends Context.Service<Capture>()('@rasm/dreamweave/hooks/capture', {
    make: Effect.fnUntraced(function* ({ capture_enabled, capture_headless }: Settings) {
        const idle = { isPrompted: false, isTouched: false };
        const [engine, activity, index, model, flight, turn] = yield* Effect.all([Engine, Activity, MemoryIndex, LanguageModel.LanguageModel, Semaphore.make(1), Ref.make(idle)]);
        const write = Effect.fnUntraced(function* (folder: string, { facts, candidateStems }: typeof Verdict.Type) {
            yield* activity.track('updating memory');
            const prompt = [
                `Memory directory: ${folder}`,
                ...(Array.isReadonlyArrayEmpty(candidateStems) ? [] : [`Candidate existing stems: ${candidateStems.join(', ')}`]),
                'Verified facts to capture:',
                ...facts.map(({ kind, claim, evidence, expiry }, at) => `${at + 1}. ${kind}: ${claim} | Evidence: ${evidence} | Expiry: ${expiry}`),
            ].join('\n');
            const { summary, faults } = yield* index.assign(folder, 'capture', { description: 'Updating project memories', prompt });
            const notes = Activity.join([...Option.toArray(summary), ...faults.map(Array.of)], ' — ');
            yield* notes.pipe(
                Option.map((line) => activity.notice(['memory capture: ', ...line])),
                Effect.transposeOption,
            );
            return summary;
        }, Effect.scoped);
        const capture = Effect.fnUntraced(
            function* (folder: string) {
                const { value } = yield* model.generateObject({ prompt: JUDGE, schema: Verdict });
                const changes = yield* Array.isReadonlyArrayEmpty(value.facts) ? Effect.succeedNone : write(folder, value);
                const mark = Option.match(changes, { onNone: () => ({ line: ['memory unchanged'], color: 'inactive' }) as const, onSome: (line) => ({ line: ['memory ', ...line], color: 'success' }) as const });
                yield* activity.report(Option.some(mark));
            },
            Effect.catchReason('AiError', 'InvalidUserInputError', () => Effect.void),
            Semaphore.withPermitsIfAvailable(flight, 1),
        );
        return {
            prompted: (isOwner: boolean, isMidTurn: boolean) => Ref.update(turn, (held) => ({ ...held, isPrompted: isOwner || (isMidTurn && held.isPrompted) })),
            touch: Ref.update(turn, (held) => ({ ...held, isTouched: true })),
            end: Ref.modify(turn, ({ isPrompted, isTouched }) => [isPrompted && !isTouched, idle]),
            run: Effect.fnUntraced(function* (folder: string) {
                const [{ isBackgroundEnabled }, surfaces, turns] = yield* Effect.all([engine.agent.limits, engine.session.surfaces, engine.session.turns]);
                const isInteractive = Array.isReadonlyArrayNonEmpty(surfaces);
                const isDue = capture_enabled && isBackgroundEnabled && turns > 0 && (isInteractive || capture_headless);
                const run = isInteractive ? engine.session.waitUntil('memory capture', capture(folder)) : capture(folder);
                yield* isDue ? run : Effect.void;
            }),
        };
    }),
}) {
    static readonly agent = ({ capture_model, capture_writer_effort }: Settings) => ({
        ...MemoryIndex.agent(capture_model, capture_writer_effort),
        maxTurns: 8,
        description: 'Writes verified project memories silently',
        prompt: [
            'You are the silent Dreamweave memory writer. Follow the preloaded dreamweave:memory skill ([01]-[06]), and write only traps and mistakes.',
            'Inspect candidateStems or search the memory directory first; update an existing memory in place if it owns the fact, otherwise create a new topic .md file.',
            'Never write MEMORY.md (regenerated automatically on every write). Use memory_remove only when deleting a superseded topic file.',
            'If a tool result reports index.py validation errors, fix them before stopping. When done, reply with one concise summary line.',
        ].join('\n'),
    });
    static readonly layer = (settings: Settings) => Layer.provide(Layer.effect(Capture, Capture.make(settings)), [Activity.layer, MemoryIndex.layer, EngineLanguageModel.layer(settings.capture_judge_effort === 'session' ? {} : { effort: settings.capture_judge_effort })]);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture };
