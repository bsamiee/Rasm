import { Edits } from '#/ast/edits';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { recurrence } from '#/ast/recurrence';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const FOLDS = new Set(['at', 'join', 'reduce']);
const READS = new Set(['0', 'length']);
const FOLDED = { 'Effect.map(Stream.runCollect($stream), ($items) => $items.length)': 'Stream.runCount($stream)', 'Effect.map(Stream.runCollect($stream), Array.head)': 'Stream.runHead($stream)', 'Effect.map(Stream.runCollect($stream), Array.last)': 'Stream.runLast($stream)' };
const PRESERVES_COMPLETION = new Set(['as', 'drop', 'dropRight', 'filter', 'filterMap', 'map', 'rechunk', 'scan']);

// --- [TYPES] ---------------------------------------------------------------------------

type Completion = 'open' | 'finite' | 'unknown';

// --- [OPERATIONS] ----------------------------------------------------------------------

const completion = (program: Program, stream: Site): Completion =>
    program.fold<Completion>(stream, 'Stream', 'unknown', ({ name, subject, rest: [first, second] }, previous) => {
        const isPerpetual = (policy: Site) => ['open', 'ineffective'].includes(recurrence(program, policy));
        const open = (): Completion => 'open';
        const finite = (): Completion => 'finite';
        const when = (holds: boolean): Completion => (holds ? previous() : 'unknown');
        const repeated = (): Completion => (previous() === 'unknown' ? 'unknown' : 'open');
        const completions: Partial<Record<string, () => Completion>> = {
            never: open,
            tick: open,
            iterate: open,
            make: finite,
            succeed: finite,
            forever: repeated,
            repeat: () => (isPerpetual(first) ? repeated() : when(previous() === 'open')),
            take: () => when(program.value(first)?.value === Infinity),
            takeWhile: () => when(Nodes.isLiteral(Nodes.returned(first), true)),
            takeUntil: () => when(Nodes.isLiteral(Nodes.returned(first), false)),
            range: () => (Number.isFinite(program.value(subject)?.value) && program.value(first)?.value === Infinity ? 'open' : 'unknown'),
            fromSchedule: () => (isPerpetual(subject) ? 'open' : 'unknown'),
            fromEventListener: () => (first !== undefined && program.isOption(second, 'once', [undefined, false]) ? 'open' : 'unknown'),
        };
        return (completions[name] ?? (PRESERVES_COMPLETION.has(name) ? previous : undefined))?.() ?? 'unknown';
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const streams = defineRules(import.meta.url, {
    'no-fold-over-run-collect': {
        type: 'problem',
        description: 'Report collection of a stream that cannot finish or whose elements do not need to be retained',
        messages: {
            copied: { fix: '`Stream.runCollect` already returns an array, use it directly' },
            folded: { fix: 'Every element is held to compute one value, fold the stream with `Stream.mkString`, `runCount`, `runHead`, `runLast`, or `runFold`' },
            unbounded: 'This stream has no terminating step before collection. Bound the stream or consume its elements with `Stream.runForEach`',
        },
        uses: { Stream: ['runCollect'] },
        member: (member, program) => {
            const applied = program.applied(member);
            const collected = applied?.node ?? member;
            const isOpen = completion(program, applied?.subject) === 'open' && !program.canCancel(collected);

            const next = program.next(collected);
            const fold = program.is(next?.callee, { Effect: ['map'] }) ? next?.rest[0] : undefined;
            const read = Nodes.as(Nodes.head(Nodes.returned(fold)), 'MemberExpression');
            const names = Nodes.call(read) === undefined ? READS : FOLDS;
            const isRead = Nodes.isCallable(fold) && read !== undefined && names.has(Nodes.key(read) ?? '') && program.reads(fold.params[0]).includes(read.object);
            const isFolded = isRead || program.is(Nodes.head(fold), { Array: ['head', 'join', 'last', 'reduce'] });

            const items = Nodes.as(program.result(collected).parent, 'YieldExpression');
            const list = Nodes.owner(Nodes.owner(items, 'SpreadElement', 'argument'), 'ArrayExpression', 'elements');
            const call = Nodes.argument(items, 0);
            const isCopied = list?.elements.length === 1 || (call?.arguments.length === 1 && (program.is(call.callee, { Array: ['fromIterable'] }) || program.isGlobal(Nodes.receiver(call, 'from'), 'Array')));
            const copy = list ?? call;
            return [
                isOpen && { node: collected, messageId: 'unbounded' },
                !isOpen && next !== undefined && isFolded && { node: next.node, messageId: 'folded', to: Edits.rewrite(program, next.node, FOLDED) },
                !isOpen && isCopied && items !== undefined && copy !== undefined && { node: items.parent, messageId: 'copied', captures: { $items: items }, to: Edits.to(program, copy, '$items', { $items: items }) },
            ];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { streams };
