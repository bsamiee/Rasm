import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FOLDS = new Set(['at', 'join', 'reduce']);
const FOLDED = {
    'Effect.map(Stream.runCollect($stream), ($items) => $items.length)': 'Stream.runCount($stream)',
    'Effect.map(Stream.runCollect($stream), Array.head)': 'Stream.runHead($stream)',
    'Effect.map(Stream.runCollect($stream), Array.last)': 'Stream.runLast($stream)',
};
const PRESERVES_COMPLETION = new Set(['as', 'drop', 'dropRight', 'filter', 'filterMap', 'map', 'rechunk', 'scan']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const completion = (sourceCode: SourceCode, stages: readonly ESTree.Node[], seen: ReadonlySet<ESTree.Node> = new Set()): 'open' | 'finite' | 'unknown' => {
    const [first, ...steps] = stages;
    const start = Scopes.origin(sourceCode, first);
    const active = start === undefined ? seen : new Set([...seen, start]);
    const apply = (stage: ESTree.Node | undefined, prior?: ReturnType<typeof completion>): ReturnType<typeof completion> => {
        const member = Members.of(sourceCode, Nodes.head(stage));
        const name = member?.module === 'Stream' ? member.name : undefined;
        const [head, tail, options] = stage?.type === 'CallExpression' ? stage.arguments : [];
        const argument = prior === undefined ? tail : head;
        const policy = Scopes.origin(sourceCode, name === 'fromSchedule' ? head : argument);
        const perpetual = Members.isCore(sourceCode, Nodes.head(policy), { Schedule: ['forever', 'spaced', 'fixed', 'exponential', 'fibonacci', 'windowed'] });
        const repeats = name === 'forever' || (name === 'repeat' && perpetual);
        const passes = name !== undefined && (PRESERVES_COMPLETION.has(name) || name === 'repeat' || (name === 'take' && Scopes.value(sourceCode, argument)?.value === Infinity) || ((name === 'takeWhile' || name === 'takeUntil') && Nodes.isLiteral(Nodes.returned(argument), name === 'takeWhile')));
        const once = name === 'fromEventListener' ? Scopes.property(sourceCode, options, 'once') : undefined;
        const capture = name === 'fromEventListener' ? Scopes.value(sourceCode, options) : undefined;
        const listener = options === undefined || (capture !== undefined && (capture.value === undefined || typeof capture.value === 'boolean')) || once === null || Scopes.value(sourceCode, once)?.value === false;
        const periodic = name === 'never' || name === 'tick' || name === 'iterate';
        const endless = prior === undefined && (periodic || (name === 'fromEventListener' && tail !== undefined && listener) || (name === 'fromSchedule' && perpetual) || (name === 'range' && Number.isFinite(Scopes.value(sourceCode, head)?.value) && Scopes.value(sourceCode, tail)?.value === Infinity));
        const previous = passes || repeats ? (prior ?? completion(sourceCode, head === undefined ? [] : [head], active)) : undefined;
        const repeated = repeats && previous !== undefined && previous !== 'unknown';
        const preserved = name === 'repeat' && previous !== 'open' ? undefined : previous;
        const source = prior === undefined && (name === 'make' || name === 'succeed') ? 'finite' : 'unknown';
        return endless || repeated ? 'open' : (preserved ?? source);
    };
    const nested = Pipes.steps(sourceCode, start);
    return start === undefined || seen.has(start) ? 'unknown' : steps.reduce((prior, stage) => apply(Scopes.origin(sourceCode, stage), prior), nested.length === 0 ? apply(start) : completion(sourceCode, nested, active));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const streams = Rule.family(import.meta.url, {
    'no-fold-over-run-collect': {
        type: 'problem',
        description: 'Report collection of a stream that cannot finish or whose elements do not need to be retained',
        messages: {
            copied: { fix: '`Stream.runCollect` already returns an array, use it directly' },
            folded: { fix: 'Every element is held to compute one value, fold the stream with `Stream.mkString`, `runCount`, `runHead`, `runLast`, or `runFold`' },
            unbounded: 'This stream has no terminating step before collection. Bound the stream or consume its elements with `Stream.runForEach`',
        },
        uses: { Stream: ['runCollect'] },
        member: (member, { sourceCode }) => {
            const collected = Pipes.applied(sourceCode, member)?.node ?? member;
            const next = Pipes.next(sourceCode, collected);
            const fold = Members.is(sourceCode, next?.callee, { Effect: ['map'] }) ? next?.rest[0] : undefined;
            const read = Nodes.head(Nodes.returned(fold));
            const [parameter] = Nodes.isCallable(fold) ? fold.params : [];
            const key = Nodes.key(read);
            const isOwnFold = read?.type === 'MemberExpression' && (Nodes.call(read) === undefined ? key === '0' || key === 'length' : FOLDS.has(key ?? '')) && Scopes.reads(Scopes.declared(sourceCode, parameter)).includes(read.object);
            const steps = Pipes.steps(sourceCode, collected.parent);
            const at = steps.indexOf(collected);
            const argument = collected.type === 'CallExpression' ? collected.arguments.slice(0, 1) : [];
            const noEnd = completion(sourceCode, at > 0 ? steps.slice(0, at) : argument) === 'open' && !Pipes.canCancel(sourceCode, collected);
            const { parent } = Pipes.result(sourceCode, collected);
            const consumer = parent?.type === 'YieldExpression' ? parent.parent : null;
            const callee = consumer?.type === 'CallExpression' && consumer.arguments.length === 1 ? consumer.callee : undefined;
            const copy =
                (consumer?.type === 'SpreadElement' && consumer.parent.type === 'ArrayExpression' && consumer.parent.elements.length === 1) ||
                Members.is(sourceCode, callee, { Array: ['fromIterable'] }) ||
                (callee?.type === 'MemberExpression' && Nodes.key(callee) === 'from' && Scopes.isGlobal(sourceCode, callee.object, 'Array'));
            return [
                noEnd ? [{ node: collected, messageId: 'unbounded' }] : [],
                !noEnd && next !== undefined && (isOwnFold || Members.is(sourceCode, Nodes.head(fold), { Array: ['head', 'join', 'last', 'reduce'] })) ? [{ node: next.node, messageId: 'folded', to: Edits.rewrite(sourceCode, next.node, FOLDED) }] : [],
                !noEnd && copy && consumer !== null && parent?.type === 'YieldExpression' ? [{ node: consumer, messageId: 'copied', captures: { $items: parent }, to: Edits.to(sourceCode, consumer.type === 'SpreadElement' ? consumer.parent : consumer, '$items', { $items: parent }) }] : [],
            ];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { streams };
