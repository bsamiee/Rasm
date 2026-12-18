import { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import type { Args, Frozen, ToolCallResult } from 'claude-code';
import { Array, Effect, FileSystem, Option, Path, Result, Schema } from 'effect';
import { Activity } from '#/hooks/state/activity';
import { Memories } from '#/hooks/state/memories';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ITEM = /^[\t ]*[*+\-][\t ]+/v;
const CONTINUATION = /^[\t ]+\S/v;
const HEADING = /^#{1,6}[\t ]/v;
const UNWORDED = /[\s\p{P}\p{S}]+/gv;

// --- [MODELS] --------------------------------------------------------------------------

class Rule extends Schema.Opaque<Rule>()(
    Schema.Struct({
        target: Schema.Literals(['user_instruction', 'project_instruction']).annotate({ description: 'user_instruction for a rule that holds in every repository, project_instruction for one that holds in this repository alone' }),
        anchor: Schema.NonEmptyString.annotate({ description: 'Exact text of one line already in that instruction file: the heading or lead-in sentence of the section the rule belongs under, or one item of its list' }),
        line: Schema.NonEmptyString.annotate({ description: 'The rule as one list item in the voice and form of its neighbours, without the list marker' }),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const worded = (text: string) => text.replaceAll(UNWORDED, ' ').trim().toLowerCase();

const apply = Effect.fnUntraced(function* ({ target, anchor, line }: Pick<Rule, 'target' | 'anchor' | 'line'>) {
    const [engine, memories, activity, fs, path] = yield* Effect.all([Engine, Memories, Activity, FileSystem.FileSystem, Path.Path]);
    const refusal = (detail: string) => HarnessError.of({ _tag: 'Refused', event: 'tool.run', detail }, target);
    const [[found, ...rest], refusals] = Array.separate(
        yield* Effect.forEach(
            yield* memories.loadedFiles(target),
            (file) =>
                Effect.map(Effect.all([engine.files.stat(file), fs.readFileString(file)]), ([{ version }, text]) =>
                    Result.gen(function* () {
                        const lines = text.split('\n');
                        const rule = yield* Result.liftPredicate(
                            line.trim(),
                            (held) => worded(held) !== '' && !held.includes('\n'),
                            () => 'the rule must be one line of words',
                        );
                        const [hit, ...more] = lines.flatMap((held, row) => (held.trim() === anchor.trim() ? [row] : []));
                        const start = yield* hit !== undefined && Array.isReadonlyArrayEmpty(more) ? Result.succeed(hit) : Result.fail(`the anchor matches ${hit === undefined ? 0 : more.length + 1} lines, name exactly one line of the file`);
                        const named = lines[start] ?? '';
                        const section = Array.takeWhile(lines.slice(start + 1), (held) => !HEADING.test(held));
                        const reach = HEADING.test(named) ? section : Array.takeWhile(section, (held) => ITEM.test(held) || held.trim() === '');
                        const first =
                            start +
                            (yield* Result.fromOption(
                                Array.findFirstIndex([named, ...reach], (held) => ITEM.test(held)),
                                () => 'no list follows the anchor: name a heading whose section holds a list, the sentence a list follows, or one item of the list',
                            ));
                        const end = first + Array.takeWhile(lines.slice(first), (held) => ITEM.test(held) || CONTINUATION.test(held)).length;
                        return yield* Option.match(
                            Array.findFirstIndex(lines, (held) => worded(held) === worded(rule)),
                            {
                                onSome: (row) => Result.succeed({ file, row, write: Option.none() }),
                                onNone: () =>
                                    Result.map(
                                        Result.fromNullishOr(version, () => `${path.basename(file)} carries no version to write against`),
                                        (held) => ({ file, row: end, write: Option.some({ text: [...lines.slice(0, end), `${ITEM.exec(lines[first] ?? '')?.[0] ?? ''}${rule}`, ...lines.slice(end)].join('\n'), version: held }) }),
                                    ),
                            },
                        );
                    }),
                ),
            { concurrency: 'unbounded' },
        ),
    );
    const placed = yield* found !== undefined && Array.isReadonlyArrayEmpty(rest)
        ? Effect.succeed(found)
        : Effect.fail(refusal(found === undefined ? Array.match(refusals, { onEmpty: () => `this session loads no ${target} file`, onNonEmpty: (held) => Array.dedupe(held).join('; ') }) : 'the anchor fits several loaded instruction files, name a line only one of them holds'));
    yield* Option.map(placed.write, ({ text, version }) => Effect.flatMap(engine.files.writeIf(placed.file, text, version), ({ isSet }) => (isSet ? Effect.void : Effect.fail(refusal(`${path.basename(placed.file)} changed while the rule was placed, promote it again`))))).pipe(Effect.transposeOption);
    const at = `${path.join(path.basename(path.dirname(placed.file)), path.basename(placed.file))}:${placed.row + 1}`;
    yield* activity.report(Option.some(Activity.Outcome.Promoted({ file: at })));
    return { at, isNew: Option.isSome(placed.write) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const promotion = {
    Rule,
    apply,
    tools: {
        memory_promote: {
            input: Schema.Struct({ ...Rule.fields, stem: Schema.optional(Schema.NonEmptyString.annotate({ description: 'Stem of the memory file the rule graduates from, removed once the rule stands in the instruction file' })) }),
            description: 'Promotes one standing owner rule into the loaded CLAUDE.md it belongs to, as one list item added at the end of the list under the anchor line, then removes the memory file it came from and regenerates MEMORY.md',
            run: Effect.fnUntraced(
                function* ({ stem, ...rule }: { readonly stem?: string | undefined } & Pick<Rule, 'target' | 'anchor' | 'line'>, e: Frozen<Args<'tool.run'>>) {
                    const memories = yield* Memories;
                    const source = Option.getOrElse(yield* memories.agentRole(e.agentId), () => 'manual' as const);
                    const { at, isNew } = yield* apply(rule);
                    const removed = yield* Option.all({ held: Option.fromUndefinedOr(stem), folder: yield* memories.resolveRoot }).pipe(
                        Option.map(({ held, folder }) =>
                            memories.removeTopic(folder, held, source).pipe(
                                Effect.map((outcome) => [`removed ${held}.md`, ...Option.toArray(Memories.report(outcome))].join('\n')),
                                Effect.catchReason('HarnessError', 'Refused', ({ detail }) => Effect.succeed(`${held}.md stays: ${detail ?? 'removal refused'}`)),
                            ),
                        ),
                        Effect.transposeOption,
                    );
                    return { result: [isNew ? `promoted to ${at}` : `already stands at ${at}`, ...Option.toArray(removed)].join('\n') } satisfies ToolCallResult;
                },
                Effect.catchReason('HarnessError', 'Refused', ({ detail }) => Effect.succeed<ToolCallResult>({ deny: `memory_promote: ${detail ?? 'refused'}` })),
            ),
        },
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { promotion };
