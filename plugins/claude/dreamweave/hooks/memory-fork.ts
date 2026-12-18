import { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Model } from '@rasm/claude-harness/session/model';
import { Array, Effect, Match, Option, Record, Schema } from 'effect';
import { Activity } from '#/hooks/state/activity';
import { Memories } from '#/hooks/state/memories';
import { Settings } from '#/hooks/state/settings';

// --- [CONSTANTS] -----------------------------------------------------------------------

const JUDGE_PROMPT = [
    'Read ONLY the latest turn. Save a memory only for one of these, seen in this turn:',
    '- trap: a tool, compiler, package, or host behaved against its docs or against what the agent expected, with the fix that worked',
    '- mistake: the agent did something that broke work, with what broke and what to do instead',
    'Never save owner wishes, preferences, taste, designs, plans, or decisions; pointers to files, folders, runbooks, or accounts; anything CLAUDE.md, AGENTS.md, a skill, a tracked file, or a lint config already says; status, progress, or one run\'s output; guesses; or facts about another repository.',
    'When in doubt, reply Skip.',
    'List in candidateStems the MEMORY.md stems that already cover the subject.',
    'Reply with ONLY raw JSON matching one of:',
    '{"_tag":"Skip"}',
    '{"_tag":"Capture","facts":[{"kind":"trap"|"mistake","claim":"...","evidence":"...","expiry":"..."}],"candidateStems":["..."]}',
].join('\n');

const CAPTURE_AGENT_PROMPT = [
    'You are the silent Dreamweave memory writer. Follow the preloaded dreamweave:memory skill ([01]-[06]), and write only traps and mistakes.',
    'Inspect candidateStems or search the memory directory first; update an existing memory in place if it owns the fact, otherwise create a new topic .md file.',
    'Never write MEMORY.md (regenerated automatically on every write). Use memory_remove only when deleting a superseded topic file.',
    'If a tool result reports index.py validation errors, fix them before stopping. When done, reply with one concise summary line.',
].join('\n');

// --- [MODELS] --------------------------------------------------------------------------

class CandidateFact extends Schema.Opaque<CandidateFact>()(Schema.Struct({ kind: Schema.Literals(['trap', 'mistake']), claim: Schema.NonEmptyString, evidence: Schema.NonEmptyString, expiry: Schema.NonEmptyString })) {}

class CaptureVerdict extends Schema.Opaque<CaptureVerdict>()(Schema.TaggedStruct('Capture', { facts: Schema.NonEmptyArray(CandidateFact), candidateStems: Schema.Array(Schema.String) })) {}

const JudgeVerdict = Schema.Union([Schema.TaggedStruct('Skip', {}), CaptureVerdict]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const runCaptureFlow = Effect.fnUntraced(function* (folder: string) {
    const [engine, model, memories, settings, activity] = yield* Effect.all([Engine, Model, Memories, Settings, Activity]);
    yield* memories.withSingleFlight(
        'fork',
        Effect.gen(function* () {
            const config = yield* settings.current;
            const write = Effect.fnUntraced(
                function* (verdict: CaptureVerdict) {
                    const since = yield* memories.head(folder);
                    const agentType = yield* engine.agent.register({
                        name: Memories.agents.fork,
                        description: 'Writes verified project memories silently',
                        prompt: CAPTURE_AGENT_PROMPT,
                        skills: [`${engine.plugin.name}:memory`],
                        tools: ['Read', 'Write', 'Edit', 'Grep', 'Glob', ...Option.toArray(Record.get(engine.plugin.tools, 'memory_remove'))],
                        permissionMode: 'acceptEdits',
                        model: 'inherit',
                        ...(config.fork_writer_effort !== 'session' && { effort: config.fork_writer_effort }),
                        maxTurns: 8,
                        background: true,
                    });
                    const { reason } = yield* engine.agent
                        .run({
                            subagentType: agentType,
                            description: 'Updating project memories',
                            prompt: [
                                `Memory directory: ${folder}`,
                                ...(Array.isReadonlyArrayNonEmpty(verdict.candidateStems) ? [`Candidate existing stems: ${verdict.candidateStems.join(', ')}`] : []),
                                'Verified facts to capture:',
                                ...verdict.facts.map(({ kind, claim, evidence, expiry }, index) => `${index + 1}. ${kind}: ${claim} | Evidence: ${evidence} | Expiry: ${expiry}`),
                            ].join('\n'),
                            ...(config.fork_model !== 'session' && { model: config.fork_model }),
                        })
                        .pipe(Effect.ensuring(memories.unregisterRole('fork')));
                    const indexed = yield* memories.reindex(folder, { source: 'fork', since: Option.getOrUndefined(since) });
                    const changes = Memories.describe(indexed);
                    const notes = [...Option.toArray(changes), ...[...(reason === 'answer' ? [] : [`writer stopped on ${reason}`]), ...(indexed.failed ? Option.toArray(Memories.report(indexed)).map((report) => `index failed: ${report}`) : [])].map(Array.of)];
                    yield* activity.report(changes.pipe(Option.match({ onNone: () => Activity.Outcome.Skipped(), onSome: (held) => Activity.Outcome.Captured({ changes: held }) }), Option.some));
                    yield* Option.match(Activity.join(notes, ' — '), { onNone: () => Effect.void, onSome: (line) => activity.notice(['memory capture: ', ...line]) });
                },
                Effect.scoped,
                (effect) => activity.track('updating memory', effect),
            );
            const judged = yield* model.forkJson({ prompt: JUDGE_PROMPT, ...(config.fork_effort !== 'session' && { effort: config.fork_effort }), schema: JudgeVerdict });
            const verdict = yield* Model.ForkParsed.$match(judged, {
                Answered: ({ value }): Effect.Effect<Option.Option<typeof JudgeVerdict.Type>, HarnessError> => Effect.succeedSome(value),
                NothingToFork: () => Effect.succeedNone,
                Aborted: () => Effect.succeedNone,
                ApiError: ({ error }) => Effect.fail(HarnessError.of({ _tag: 'Refused', event: 'model.fork', detail: error }, 'judge')),
                EmptyReply: () => Effect.fail(HarnessError.of({ _tag: 'InvalidReply', detail: 'empty' }, 'judge')),
                InvalidJson: ({ detail }) => Effect.fail(HarnessError.of({ _tag: 'InvalidReply', detail }, 'judge')),
            });
            yield* Option.map(verdict, (held) =>
                Match.valueTags(held, {
                    Skip: () => activity.report(Option.some(Activity.Outcome.Skipped())),
                    Capture: write,
                }),
            ).pipe(Effect.transposeOption, Effect.asVoid);
        }),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const memoryFork = {
    maybeRun: Effect.fnUntraced(function* (folder: string, ownerPrompt: Option.Option<string>) {
        const [engine, memories, settings] = yield* Effect.all([Engine, Memories, Settings]);
        const [config, touched, busy, turns, interactive, { isBackgroundEnabled }] = yield* Effect.all([settings.current, memories.wasTouchedThisTurn, memories.isInFlight('fork'), engine.turnCount, engine.isInteractive, engine.agent.limits]);
        const isEligible = config.fork_enabled && isBackgroundEnabled && !touched && !busy && turns > 0 && (interactive || config.fork_sync_headless);
        yield* isEligible
            ? ownerPrompt.pipe(
                  Option.map(() => (interactive ? engine.detach('memory capture', runCaptureFlow(folder)) : runCaptureFlow(folder))),
                  Effect.transposeOption,
              )
            : Effect.void;
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { memoryFork };
