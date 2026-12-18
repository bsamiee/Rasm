import { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import type { Args, Frozen, ToolCallResult } from 'claude-code';
import { Array, Effect, FileSystem, Option, Path, Result, Schema } from 'effect';
import { Activity } from '#/hooks/state/activity';
import { Memories } from '#/hooks/state/memories';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ITEM = /^(?<lead>[\t ]*[*+\-][\t ]+)(?<body>.*)$/v;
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

const place = (text: string, { anchor, line }: Pick<Rule, 'anchor' | 'line'>) =>
    Result.gen(function* () {
        const lines = text.split('\n');
        const rule = yield* Result.liftPredicate(
            line.trim(),
            (held) => held !== '' && !held.includes('\n'),
            () => 'the rule must be one line',
        );
        const [at, ...more] = lines.flatMap((held, row) => (held.trim() === anchor.trim() ? [row] : []));
        const start = yield* at !== undefined && Array.isReadonlyArrayEmpty(more) ? Result.succeed(at) : Result.fail(`the anchor matches ${at === undefined ? 0 : more.length + 1} lines, name exactly one line of the file`);
        const named = lines[start] ?? '';
        const section = Array.takeWhile(lines.slice(start + 1), (held) => !HEADING.test(held));
        const reach = HEADING.test(named) ? section : Array.takeWhile(section, (held) => ITEM.test(held) || held.trim() === '');
        const first = ITEM.test(named) ? start : start + 1 + (yield* Result.fromOption(Array.findFirstIndex(reach, (held) => ITEM.test(held)), () => 'no list follows the anchor: name a heading whose section holds a list, the sentence a list follows, or one item of the list'));
        const row = first + Array.takeWhile(lines.slice(first), (held) => ITEM.test(held) || CONTINUATION.test(held)).length;
        const lead = ITEM.exec(lines[first] ?? '')?.groups?.['lead'] ?? '';
        return Option.match(Array.findFirstIndex(lines, (held) => worded(ITEM.exec(held)?.groups?.['body'] ?? held) === worded(rule)), {
            onSome: (present) => ({ text, row: present, isNew: false }),
            onNone: () => ({ text: [...lines.slice(0, row), `${lead}${rule}`, ...lines.slice(row)].join('\n'), row, isNew: true }),
        });
    });

const apply = Effect.fnUntraced(function* (rule: Pick<Rule, 'target' | 'anchor' | 'line'>) {
    const [engine, memories, activity, fs, path] = yield* Effect.all([Engine, Memories, Activity, FileSystem.FileSystem, Path.Path]);
    const refuse = (detail: string) => Effect.fail(HarnessError.of({ _tag: 'Refused', event: 'tool.run', detail }, rule.target));
    const read = yield* Effect.forEach(yield* memories.loadedFiles(rule.target), (file) => Effect.map(Effect.all([engine.files.stat(file), fs.readFileString(file)]), ([{ version }, text]) => ({ file, version, placed: place(text, rule) })), { concurrency: 'unbounded' });
    const [found, ...rest] = Array.filterMap(read, ({ placed, ...held }) => Result.map(placed, (placement) => ({ ...held, ...placement })));
    const refusals = read.flatMap(({ placed }) => (Result.isFailure(placed) ? [placed.failure] : []));
    const placed = yield* found !== undefined && Array.isReadonlyArrayEmpty(rest) ? Effect.succeed(found) : refuse(found === undefined ? Array.match(refusals, { onEmpty: () => `this session loads no ${rule.target} file`, onNonEmpty: (held) => Array.dedupe(held).join('; ') }) : 'the anchor fits several loaded instruction files, name a line only one of them holds');
    yield* placed.isNew ? engine.files.writeIf(placed.file, placed.text, placed.version) : Effect.void;
    const at = `${path.join(path.basename(path.dirname(placed.file)), path.basename(placed.file))}:${placed.row + 1}`;
    yield* activity.report(Option.some(Activity.Outcome.Promoted({ file: at })));
    return { at, file: placed.file, isNew: placed.isNew };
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
                    const role = yield* Option.fromUndefinedOr(e.agentId).pipe(Option.map(memories.agentRole), Effect.transposeOption, Effect.map(Option.flatten));
                    const { at, isNew } = yield* apply(rule);
                    const removed = yield* Option.all({ held: Option.fromUndefinedOr(stem), folder: yield* memories.resolveRoot }).pipe(
                        Option.map(({ held, folder }) =>
                            memories.removeTopic(folder, held, Option.getOrElse(role, () => 'manual' as const)).pipe(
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
