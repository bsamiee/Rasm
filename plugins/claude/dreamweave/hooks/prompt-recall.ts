import type { HarnessError } from '@rasm/claude-harness/errors';
import type { Args, EventResult, Frozen } from 'claude-code';
import { Array, Effect, Match, Option, Path, Struct } from 'effect';
import { Memories } from '#/hooks/state/memories';
import { RecallIndex } from '#/hooks/state/recall-index';

// --- [TYPES] ---------------------------------------------------------------------------

type NextOf<N extends 'prompt.submit' | 'tool.call' | 'session.compact'> = (input: Frozen<Args<N>>) => Effect.Effect<EventResult<N>, HarnessError>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMITS = { cues: 3, contextChars: 1024 } as const;
const SHELL = /^\s*<bash-input>(?<command>[\s\S]*?)<\/bash-input>/u;
const MARKUP = /<pasted_content\b[\s\S]*?<\/pasted_content[^>]*>|<!--[\s\S]*?-->|^[ \t]*>.*$/gmu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const promptRecall = {
    hooks: {
        'prompt.submit': {
            match: { origin: [{ kind: 'composer' }, { kind: 'bridge' }, { kind: 'sdk' }] as const },
            run: (e: Frozen<Args<'prompt.submit'>>, next: NextOf<'prompt.submit'>) =>
                e.isMeta === true || e.command !== undefined
                    ? next(e)
                    : Effect.gen(function* () {
                          const [memories, index] = yield* Effect.all([Memories, RecallIndex]);
                          const query = (SHELL.exec(e.text)?.groups?.['command'] ?? e.text).replaceAll(MARKUP, ' ').trim();
                          const folder = query === '' ? Option.none<string>() : yield* memories.resolveRoot;
                          const picked = yield* Option.map(
                              folder,
                              Effect.fnUntraced(function* (dir) {
                                  const [files, canCue] = yield* Effect.all([memories.listFiles(dir), memories.canCue]);
                                  const corpus = yield* index.refresh(dir, files);
                                  const hits = Array.take(RecallIndex.rank(corpus, query).filter(canCue), LIMITS.cues);
                                  return Array.isReadonlyArrayNonEmpty(hits) ? Option.some({ dir, hits }) : Option.none();
                              }),
                          ).pipe(Effect.transposeOption, Effect.map(Option.flatten));
                          const answer = yield* Option.match(picked, {
                              onNone: () => next(e),
                              onSome: ({ dir, hits }) => {
                                  const raw = [
                                      `Memory files in ${dir} share rare words with this prompt; read one before acting only if its description applies, and follow the prompt where a memory disagrees:`,
                                      ...hits.map(({ file, description }) => (description === '' ? `- ${file.name}` : `- ${file.name}: ${description}`)),
                                  ].join('\n');
                                  const block = raw.length > LIMITS.contextChars ? `${raw.slice(0, LIMITS.contextChars - 3)}...` : raw;
                                  return next({ ...e, context: [...(e.context ?? []), block] });
                              },
                          });
                          yield* Effect.when(
                              Effect.all(
                                  [memories.recordCues(Option.match(picked, { onNone: Array.empty, onSome: Struct.get('hits') })), Option.map(picked, ({ hits }) => Effect.logDebug('prompt recall cued').pipe(Effect.annotateLogs({ stems: hits.map(({ file }) => file.stem).join(',') }))).pipe(Effect.transposeOption)],
                                  { discard: true },
                              ),
                              Effect.succeed(answer.drop === undefined),
                          );
                          return answer;
                      }),
        },
        'tool.call': {
            match: { tool: ['Read', 'Write', 'Edit'] as const, file_path: /\.md$/u },
            run: (e: Frozen<Args<'tool.call'>>, next: NextOf<'tool.call'>) =>
                Match.value(e).pipe(
                    Match.when({ tool: Match.is('Read', 'Write', 'Edit') }, ({ tool, file_path, agentId }) =>
                        Effect.tap(next(e), (answer) =>
                            Effect.when(
                                Effect.gen(function* () {
                                    const [memories, path] = yield* Effect.all([Memories, Path.Path]);
                                    const base = path.basename(file_path);
                                    const folder = Memories.isTopicFile(base) ? yield* memories.resolveRoot : Option.none<string>();
                                    yield* Option.map(
                                        folder,
                                        Effect.fnUntraced(function* (held) {
                                            const parent = path.dirname(file_path);
                                            const matches = parent === held || (yield* memories.realPath(parent)) === held;
                                            yield* Effect.when(tool === 'Read' ? memories.recordRecalls(held, [base.slice(0, -3)]) : memories.markLoadedFile(held, base), Effect.succeed(matches));
                                        }),
                                    ).pipe(Effect.transposeOption);
                                }),
                                Effect.succeed(agentId === undefined && answer.deny === undefined && answer.isError !== true),
                            ),
                        ),
                    ),
                    Match.orElse(next),
                ),
        },
        'session.compact': (e: Frozen<Args<'session.compact'>>, next: NextOf<'session.compact'>) =>
            Effect.tap(next(e), (result) =>
                Effect.when(
                    Memories.use((memories) => memories.clearSurfaced),
                    Effect.succeed(e.trigger !== 'precompute' && e.agentId === undefined && result.skip === undefined),
                ),
            ),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { promptRecall };
