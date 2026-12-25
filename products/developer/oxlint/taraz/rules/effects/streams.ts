import type { Stream } from 'effect';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import { recurrence } from '#/ast/recurrence';
import { Template } from '#/ast/template';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const FOLDS = new Set(['at', 'join', 'reduce']);
const READS = new Set(['0', 'length']);
const FOLDED = { 'Effect.map(Stream.runCollect($stream), ($items) => $items.length)': 'Stream.runCount($stream)', 'Effect.map(Stream.runCollect($stream), Array.head)': 'Stream.runHead($stream)', 'Effect.map(Stream.runCollect($stream), Array.last)': 'Stream.runLast($stream)' };
const PRESERVES_COMPLETION = new Set<string>(['as', 'drop', 'dropRight', 'filter', 'filterMap', 'map', 'rechunk', 'scan'] satisfies readonly (keyof typeof Stream)[]);

// --- [TYPES] ---------------------------------------------------------------------------

type Completion = 'open' | 'finite' | 'unknown';

// --- [OPERATIONS] ----------------------------------------------------------------------

const completion = (program: Program, stream: Node): Completion =>
    program.fold<Completion>(stream, 'Stream', 'unknown', ({ name, subject, rest: [first, second] }, previous) => {
        const isPerpetual = (policy: Node) => ['open', 'ineffective'].includes(recurrence(program, policy));
        const open = (): Completion => 'open';
        const finite = (): Completion => 'finite';
        const when = (holds: boolean): Completion => (holds ? previous() : 'unknown');
        const repeat = (): Completion => (previous() === 'unknown' ? 'unknown' : 'open');
        const completions = {
            never: open,
            tick: open,
            iterate: open,
            make: finite,
            succeed: finite,
            forever: repeat,
            repeat: () => (isPerpetual(first) ? repeat() : when(previous() === 'open')),
            take: () => when(program.value(first)?.value === Infinity),
            takeWhile: () => when(Node.isLiteral(Node.returnValue(first), true)),
            takeUntil: () => when(Node.isLiteral(Node.returnValue(first), false)),
            range: () => (Number.isFinite(program.value(subject)?.value) && program.value(first)?.value === Infinity ? 'open' : 'unknown'),
            fromSchedule: () => (isPerpetual(subject) ? 'open' : 'unknown'),
            fromEventListener: () => (first !== undefined && program.isOption(second, 'once', [undefined, false]) ? 'open' : 'unknown'),
        } satisfies Partial<Record<keyof typeof Stream, () => Completion>>;
        const read: Partial<Record<string, () => Completion>> = completions;
        return (read[name] ?? (PRESERVES_COMPLETION.has(name) ? previous : undefined))?.() ?? 'unknown';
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
            const application = program.application(member);
            const collection = application?.node ?? member;
            const isOpen = completion(program, application?.subject) === 'open' && !program.canCancel(collection);

            const next = program.next(collection);
            const fold = program.is(next?.callee, { Effect: ['map'] }) ? next?.rest[0] : undefined;
            const read = Node.as(Node.head(Node.returnValue(fold)), 'MemberExpression');
            const names = Node.call(read) === undefined ? READS : FOLDS;
            const isRead = Node.isCallable(fold) && read !== undefined && names.has(Node.key(read) ?? '') && program.reads(fold.params[0]).includes(read.object);
            const isFolded = isRead || program.is(Node.head(fold), { Array: ['head', 'join', 'last', 'reduce'] });

            const items = Node.as(program.result(collection).parent, 'YieldExpression');
            const list = Node.owner(Node.owner(items, 'SpreadElement', 'argument'), 'ArrayExpression', 'elements');
            const call = Node.argument(items, 0);
            const isCopied = list?.elements.length === 1 || (call?.arguments.length === 1 && (program.is(call.callee, { Array: ['fromIterable'] }) || program.isGlobal(Node.receiver(call, 'from'), 'Array')));
            const copy = list ?? call;
            return [
                isOpen && { node: collection, messageId: 'unbounded' },
                !isOpen && next !== undefined && isFolded && { node: next.node, messageId: 'folded', to: Template.rewrite(program, next.node, FOLDED) },
                !isOpen && isCopied && items !== undefined && copy !== undefined && { node: items.parent, messageId: 'copied', captures: { $items: items }, to: Template.of('$items').write(program, copy, { $items: items }) },
            ];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { streams };
