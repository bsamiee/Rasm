import { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Model } from '@rasm/claude-harness/session/model';
import { Array, Effect, Option, Record, Schema, Struct } from 'effect';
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
    '5. Evidenced & Bounded: grounded in an explicit standing-scope owner rule (never task approval like "LGTM") OR a verified external/runtime trap from this turn, with a concrete observable expiry condition (never vacuous "until owner changes").',
    '6. Home: list matching existing MEMORY.md stems in candidateStems when an existing memory owns the topic.',
    'Reply with ONLY raw JSON matching one of:',
    '{"_tag":"Skip"}',
    '{"_tag":"Capture","epistemicTier":"owner_utterance"|"verified_external_trap","facts":[{"claim":"...","evidence":"...","expiry":"..."}],"candidateStems":["..."]}',
].join('\n');

const CAPTURE_AGENT_PROMPT = [
    'You are the silent Dreamweave memory writer. Follow the preloaded dreamweave:memory skill ([01]-[06]).',
    'Inspect candidateStems or search the memory directory first; update an existing memory in place if it owns the fact, otherwise create a new topic .md file.',
    'Never write MEMORY.md (regenerated automatically on every write). Use memory_remove only when deleting a superseded topic file.',
    'If a tool result reports index.py validation errors, fix them before stopping. When done, reply with one concise summary line.',
].join('\n');

// --- [MODELS] --------------------------------------------------------------------------

class CandidateFact extends Schema.Opaque<CandidateFact>()(
    Schema.Struct({
        claim: Schema.NonEmptyString,
        evidence: Schema.NonEmptyString,
        expiry: Schema.NonEmptyString,
    }),
) {}

class CaptureVerdict extends Schema.Opaque<CaptureVerdict>()(
    Schema.TaggedStruct('Capture', {
        epistemicTier: Schema.Literals(['owner_utterance', 'verified_external_trap']),
        facts: Schema.NonEmptyArray(CandidateFact),
        candidateStems: Schema.Array(Schema.String),
    }),
) {}

const JudgeVerdict = Schema.Union([Schema.TaggedStruct('Skip', {}), CaptureVerdict]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const runCaptureFlow = Effect.fnUntraced(function* (folder: string) {
    const [engine, model, memories, settings, activity] = yield* Effect.all([Engine, Model, Memories, Settings, Activity]);
    yield* memories.withSingleFlight(
        'fork',
        Effect.gen(function* () {
            const config = yield* settings.current;
            const judged = yield* model.forkJson({
                prompt: JUDGE_PROMPT,
                ...(config.fork_effort === 'session' ? {} : { effort: config.fork_effort }),
                schema: JudgeVerdict,
            });
            const capture = yield* Model.ForkParsed.$match(judged, {
                Answered: ({ value }): Effect.Effect<Option.Option<CaptureVerdict>, HarnessError> => Effect.succeed(value._tag === 'Capture' ? Option.some(value) : Option.none()),
                NothingToFork: () => Effect.succeedNone,
                Aborted: () => Effect.succeedNone,
                ApiError: ({ error }) => Effect.fail(HarnessError.of({ _tag: 'Refused', event: 'model.fork', detail: error }, 'judge')),
                EmptyReply: () => Effect.fail(HarnessError.of({ _tag: 'InvalidReply', detail: 'empty' }, 'judge')),
                InvalidJson: ({ detail }) => Effect.fail(HarnessError.of({ _tag: 'InvalidReply', detail }, 'judge')),
            });
            yield* Option.map(capture, (verdict) =>
                Effect.gen(function* () {
                    const before = yield* memories.listSnapshot(folder);
                    const agentType = yield* engine.agent.register({
                        name: 'capture',
                        description: 'Writes verified project memories silently',
                        prompt: CAPTURE_AGENT_PROMPT,
                        skills: [`${engine.plugin.name}:memory`],
                        tools: ['Read', 'Write', 'Edit', 'Grep', 'Glob', ...Option.toArray(Record.get(engine.plugin.tools, 'memory_remove'))],
                        permissionMode: 'acceptEdits',
                        model: 'inherit',
                        ...(config.fork_writer_effort === 'session' ? {} : { effort: config.fork_writer_effort }),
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
                            ...(config.fork_model === 'session' ? {} : { model: config.fork_model }),
                        })
                        .pipe(Effect.ensuring(memories.unregisterRole('fork')));
                    const dirty = yield* memories.detectDirty(folder);
                    const indexed = yield* dirty ? Effect.asSome(memories.reindex(folder, { source: 'fork' })) : Effect.succeedNone;
                    const changed = Memories.changedStems(before, yield* memories.listSnapshot(folder));
                    const notes = [
                        ...(Array.isReadonlyArrayNonEmpty(changed) ? [`captured ${changed.join(', ')}`] : []),
                        ...(reason === 'answer' ? [] : [`writer stopped on ${reason}`]),
                        ...indexed.pipe(
                            Option.filter(Struct.get('failed')),
                            Option.map(({ report }) => ['index failed', ...Option.toArray(report)].join(': ')),
                            Option.toArray,
                        ),
                    ];
                    yield* Array.match(notes, { onEmpty: () => Effect.void, onNonEmpty: (held) => engine.deliver(Engine.Delivery.Transcript({ text: `memory: ${held.join(' — ')}` })) });
                }).pipe(Effect.scoped, (effect) => activity.track('updating memory', effect)),
            ).pipe(Effect.transposeOption, Effect.asVoid);
        }),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const memoryFork = {
    maybeRun: Effect.fnUntraced(function* (folder: string, ownerPrompted: boolean) {
        const [engine, memories, settings] = yield* Effect.all([Engine, Memories, Settings]);
        const [config, touched, busy, turns, interactive, { isBackgroundEnabled }] = yield* Effect.all([settings.current, memories.wasTouchedThisTurn, memories.isInFlight('fork'), engine.turnCount, engine.isInteractive, engine.agent.limits]);
        const isEligible = config.fork_enabled && isBackgroundEnabled && ownerPrompted && !touched && !busy && turns > 0;
        const capture = interactive ? engine.detach('memory capture', runCaptureFlow(folder)) : runCaptureFlow(folder);
        yield* isEligible && (interactive || config.fork_sync_headless) ? capture : Effect.void;
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { memoryFork };
