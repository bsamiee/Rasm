import { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Model } from '@rasm/claude-harness/session/model';
import { Array, Effect, Match, Option, Record, Schema } from 'effect';
import { promotion } from '#/hooks/promotion';
import { Activity } from '#/hooks/state/activity';
import { Memories } from '#/hooks/state/memories';
import { Settings } from '#/hooks/state/settings';

// --- [CONSTANTS] -----------------------------------------------------------------------

const JUDGE_PROMPT = [
    'Evaluate ONLY the latest turn as a strict auto-memory acceptance gate.',
    'Keep a fact ONLY if it passes ALL 6 gates:',
    '1. Target-Repo: pertains to this repository or workspace (never another repo).',
    '2. Non-Derivable: not already in tracked files, loaded CLAUDE.md/AGENTS.md/skills, or lint config (runtime traps contradicting docs pass).',
    '3. Durable: useful across unrelated future tasks (no status, progress, plans, or single-run output).',
    '4. Actionable: states future action changed in 1 clause.',
    '5. Evidenced & Bounded: grounded in words of the owner stating a durable fact, trait, or bounded practice (never task approval like "LGTM") OR a verified external/runtime trap from this turn, with a concrete observable expiry condition (never vacuous "until owner changes").',
    '6. Home: list matching existing MEMORY.md stems in candidateStems when an existing memory owns the topic.',
    'Memory is background context and instruction files carry rules, so a standing owner rule is promoted, never saved: when the owner states in this turn how to act from now on, in words that hold beyond this task, reply Promote.',
    'Promote names target user_instruction for a rule that holds in every repository (gate 1 does not apply to it) or project_instruction for one that holds in this repository alone, anchor as the exact text of one line already in that loaded instruction file (the heading or lead-in sentence of the section the rule belongs under), line as the rule written as one list item in the voice and form of that list, and quote as the words of the owner from this turn, copied verbatim.',
    'Words such as "for now", "this time", or "here" mark a one-off, and a question is never a rule: neither is promoted.',
    'Reply with ONLY raw JSON matching one of:',
    '{"_tag":"Skip"}',
    '{"_tag":"Capture","epistemicTier":"owner_utterance"|"verified_external_trap","facts":[{"claim":"...","evidence":"...","expiry":"..."}],"candidateStems":["..."]}',
    '{"_tag":"Promote","target":"user_instruction"|"project_instruction","anchor":"...","line":"...","quote":"..."}',
].join('\n');

const CAPTURE_AGENT_PROMPT = [
    'You are the silent Dreamweave memory writer. Follow the preloaded dreamweave:memory skill ([01]-[06]).',
    'Inspect candidateStems or search the memory directory first; update an existing memory in place if it owns the fact, otherwise create a new topic .md file.',
    'Never write MEMORY.md (regenerated automatically on every write). Use memory_remove only when deleting a superseded topic file.',
    'If a tool result reports index.py validation errors, fix them before stopping. When done, reply with one concise summary line.',
].join('\n');

const SPACES = /\s+/gv;

// --- [MODELS] --------------------------------------------------------------------------

class CandidateFact extends Schema.Opaque<CandidateFact>()(Schema.Struct({ claim: Schema.NonEmptyString, evidence: Schema.NonEmptyString, expiry: Schema.NonEmptyString })) {}

class CaptureVerdict extends Schema.Opaque<CaptureVerdict>()(Schema.TaggedStruct('Capture', { epistemicTier: Schema.Literals(['owner_utterance', 'verified_external_trap']), facts: Schema.NonEmptyArray(CandidateFact), candidateStems: Schema.Array(Schema.String) })) {}

const JudgeVerdict = Schema.Union([Schema.TaggedStruct('Skip', {}), CaptureVerdict, Schema.TaggedStruct('Promote', { ...promotion.Rule.fields, quote: Schema.NonEmptyString })]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const flat = (text: string) => text.replaceAll(SPACES, ' ').trim().toLowerCase();

const runCaptureFlow = Effect.fnUntraced(function* (folder: string, prompt: string) {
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
                                `Epistemic tier: ${verdict.epistemicTier}`,
                                ...(Array.isReadonlyArrayNonEmpty(verdict.candidateStems) ? [`Candidate existing stems: ${verdict.candidateStems.join(', ')}`] : []),
                                'Verified facts to capture:',
                                ...verdict.facts.map(({ claim, evidence, expiry }, index) => `${index + 1}. Claim: ${claim} | Evidence: ${evidence} | Expiry: ${expiry}`),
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
                    Promote: ({ quote, ...rule }) =>
                        (flat(prompt).includes(flat(quote)) ? promotion.apply(rule) : Effect.fail(HarnessError.of({ _tag: 'Refused', event: 'model.fork', detail: 'the quoted words are not in the prompt of the owner' }, 'judge'))).pipe(
                            Effect.map(({ at, isNew }) => activity.notice([`memory promoted: ${rule.line} — ${isNew ? 'added at' : 'already stands at'} ${at}`])),
                            Effect.catchReason('HarnessError', 'Refused', ({ detail }) =>
                                Effect.succeed(write(CaptureVerdict.make({ epistemicTier: 'owner_utterance', facts: [CandidateFact.make({ claim: rule.line, evidence: `owner: ${quote}`, expiry: `once promoted into the ${rule.target} file (refused now: ${detail ?? 'no reason given'})` })], candidateStems: [] }))),
                            ),
                            Effect.flatten,
                        ),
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
                  Option.map((prompt) => (interactive ? engine.detach('memory capture', runCaptureFlow(folder, prompt)) : runCaptureFlow(folder, prompt))),
                  Effect.transposeOption,
              )
            : Effect.void;
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { memoryFork };
