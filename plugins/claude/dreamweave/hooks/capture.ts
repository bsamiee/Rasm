import { Engine } from '@rasm/claude-mods/session/engine';
import { EngineLanguageModel } from '@rasm/claude-mods/session/engine-language-model';
import type { PluginOptions } from 'claude-code';
import { Array, Config, Context, Effect, Layer, Option, Ref, Schema, Semaphore } from 'effect';
import { Activity } from '#/hooks/activity';
import { MemoryIndex } from '#/hooks/memory-index';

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
    make: Effect.gen(function* () {
        const idle = { isPrompted: false, isTouched: false };
        const { isEnabled, isHeadless, effort } = yield* Config.all({ isEnabled: Config.Boolean('capture_enabled'), isHeadless: Config.Boolean('capture_headless'), effort: Config.Literals(['session', 'low', 'medium', 'high', 'xhigh', 'max'], 'capture_judge_effort') });
        const [engine, activity, index, judge, flight, turn] = yield* Effect.all([Engine, Activity, MemoryIndex, EngineLanguageModel.make(effort === 'session' ? {} : { effort }), Semaphore.make(1), Ref.make(idle)]);
        const endTurn = Ref.modify(turn, ({ isPrompted, isTouched }) => [isPrompted && !isTouched, idle]);
        yield* engine.session.onEnd(() => endTurn);
        const write = Effect.fnUntraced(function* (folder: string, { facts, candidateStems }: typeof Verdict.Type) {
            yield* activity.track('updating memory');
            const prompt = [
                `Memory directory: ${folder}`,
                ...(Array.isReadonlyArrayEmpty(candidateStems) ? [] : [`Candidate existing stems: ${candidateStems.join(', ')}`]),
                'Verified facts to capture:',
                ...facts.map(({ kind, claim, evidence, expiry }, position) => `${position + 1}. ${kind}: ${claim} | Evidence: ${evidence} | Expiry: ${expiry}`),
            ].join('\n');
            const { summary, faults } = yield* index.runAgent(folder, 'capture', { description: 'Updating project memories', prompt });
            const notes = Activity.join([...Option.toArray(summary), ...faults.map(Array.of)], ' — ');
            yield* notes.pipe(
                Option.map((line) => activity.notice(['memory capture: ', ...line])),
                Effect.transposeOption,
            );
            return summary;
        }, Effect.scoped);
        const capture = Effect.fnUntraced(
            function* (folder: string) {
                const { value } = yield* judge.generateObject({ prompt: JUDGE, schema: Verdict });
                const changes = yield* Array.isReadonlyArrayEmpty(value.facts) ? Effect.succeedNone : write(folder, value);
                const mark = Option.match(changes, { onNone: () => ({ line: ['memory unchanged'], color: 'inactive' }) as const, onSome: (line) => ({ line: ['memory ', ...line], color: 'success' }) as const });
                yield* activity.report(Option.some(mark));
            },
            Effect.catchReason('AiError', 'InvalidUserInputError', () => Effect.void),
            Semaphore.withPermitsIfAvailable(flight, 1),
        );
        return {
            recordPrompt: (isOwner: boolean, isMidTurn: boolean) => Ref.update(turn, (current) => ({ ...current, isPrompted: isOwner || (isMidTurn && current.isPrompted) })),
            recordWrite: Ref.update(turn, (current) => ({ ...current, isTouched: true })),
            endTurn,
            run: Effect.fnUntraced(function* (folder: string) {
                const [{ isBackgroundEnabled }, surfaces, turns] = yield* Effect.all([engine.agent.limits(), engine.session.surfaces(), engine.session.turns()]);
                const isInteractive = Array.isReadonlyArrayNonEmpty(surfaces);
                const isDue = isEnabled && isBackgroundEnabled && turns > 0 && (isInteractive || isHeadless);
                const run = isInteractive ? engine.session.waitUntil(capture(folder), { label: 'memory capture' }) : capture(folder);
                yield* isDue ? run : Effect.void;
            }),
        };
    }),
}) {
    static readonly agent = (options: PluginOptions) => ({
        ...MemoryIndex.agent(options['capture_model'], options['capture_writer_effort']),
        maxTurns: 8,
        description: 'Writes verified project memories silently',
        prompt: [
            'You are the silent Dreamweave memory writer. Follow the preloaded dreamweave:memory skill ([01]-[06]), and write only traps and mistakes.',
            'Inspect candidateStems or search the memory directory first; update an existing memory in place if it owns the fact, otherwise create a new topic .md file.',
            'Never write MEMORY.md (regenerated automatically on every write). Use memory_remove only when deleting a superseded topic file.',
            'If a tool result reports index.py validation errors, fix them before stopping. When done, reply with one concise summary line.',
        ].join('\n'),
    });
    static readonly layer = Layer.provide(Layer.effect(this, this.make), [Activity.layer, MemoryIndex.layer]);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture };
