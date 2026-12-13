import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FOLDS = new Set(['at', 'join', 'reduce']);
const PRESERVES_COMPLETION = new Set(['as', 'drop', 'dropRight', 'filter', 'filterMap', 'map', 'rechunk', 'scan']);
const EFFECT_DEADLINES = { Effect: ['timeout', 'timeoutOption', 'timeoutOrElse', 'race', 'raceFirst'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const completion = (sourceCode: SourceCode, stages: readonly ESTree.Node[], seen: ReadonlySet<ESTree.Node> = new Set()): 'open' | 'finite' | 'unknown' => {
    const [first, ...steps] = stages;
    const start = Scopes.origin(sourceCode, first);
    const active = start === undefined ? seen : new Set([...seen, start]);
    const read = (node: ESTree.Node | undefined) => node === undefined ? 'unknown' : completion(sourceCode, [node], active);
    const apply = (stage: ESTree.Node | undefined, prior?: ReturnType<typeof completion>): ReturnType<typeof completion> => {
        const member = Members.of(sourceCode, Nodes.head(stage));
        const name = member?.module === 'Stream' ? member.name : undefined;
        const [head, tail, options] = stage?.type === 'CallExpression' ? stage.arguments : [];
        const argument = prior === undefined ? tail : head;
        const incoming = () => prior ?? read(head);
        const repeats = name === 'forever' || (name === 'repeat' && Members.is(sourceCode, Scopes.origin(sourceCode, argument), { Schedule: ['forever'] }));
        const passes = name !== undefined && (PRESERVES_COMPLETION.has(name) || (name === 'take' && Scopes.value(sourceCode, argument)?.value === Infinity) || ((name === 'takeWhile' || name === 'takeUntil') && Nodes.isLiteral(Nodes.returned(argument), name === 'takeWhile')));
        const once = name === 'fromEventListener' ? Scopes.property(sourceCode, options, 'once') : undefined;
        const capture = name === 'fromEventListener' ? Scopes.value(sourceCode, options) : undefined;
        const listener = options === undefined || (capture !== undefined && (capture.value === undefined || typeof capture.value === 'boolean')) || once === null || Scopes.value(sourceCode, once)?.value === false;
        const periodic = name === 'never' || name === 'tick' || name === 'iterate';
        const endless = prior === undefined && (periodic || (name === 'fromEventListener' && tail !== undefined && listener) || (name === 'fromSchedule' && Members.is(sourceCode, Scopes.origin(sourceCode, head), { Schedule: ['forever'] })) || (name === 'range' && Number.isFinite(Scopes.value(sourceCode, head)?.value) && Scopes.value(sourceCode, tail)?.value === Infinity));
        return endless
            ? 'open'
            : repeats
              ? incoming() === 'unknown' ? 'unknown' : 'open'
              : passes
                ? incoming()
                : prior === undefined && (name === 'make' || name === 'succeed') ? 'finite' : 'unknown';
    };
    const nested = Pipes.steps(sourceCode, start);
    return start === undefined || seen.has(start) ? 'unknown' : steps.reduce((prior, stage) => apply(Scopes.origin(sourceCode, stage), prior), nested.length === 0 ? apply(start) : completion(sourceCode, nested, active));
};

const deadline = (sourceCode: SourceCode, effect: ESTree.Node): boolean => {
    const next = Pipes.next(sourceCode, effect);
    const callee = Nodes.head(next?.callee);
    const option = next?.callee.type === 'CallExpression' ? next.callee.arguments[0] : next?.rest[0];
    const duration = Members.is(sourceCode, callee, { Effect: ['timeoutOrElse'] }) ? Scopes.property(sourceCode, option, 'duration') : option;
    const value = Scopes.value(sourceCode, duration)?.value;
    const indefinite = value === Infinity || value === 'Infinity' || Members.is(sourceCode, Scopes.origin(sourceCode, duration), { Duration: ['infinity'] });
    return next !== undefined && ((!indefinite && Members.is(sourceCode, callee, EFFECT_DEADLINES)) || (Members.of(sourceCode, callee)?.module === 'Effect' && deadline(sourceCode, next.node)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noFoldOverRunCollect = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report collection of a stream that cannot finish or whose elements do not need to be retained',
    messages: {
        copied: '`Stream.runCollect` already returns an array, use it directly',
        folded: 'Every element is held to compute one value, fold the stream with `Stream.mkString`, `runCount`, `runHead`, `runLast`, or `runFold`',
        unbounded: 'This stream has no terminating step before collection. Bound the stream or consume its elements with `Stream.runForEach`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Stream: ['runCollect'] }).flatMap((member) => {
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
                const noEnd = completion(sourceCode, at > 0 ? steps.slice(0, at) : argument) === 'open' && !deadline(sourceCode, collected);
                const { parent } = Pipes.result(sourceCode, collected);
                const consumer = parent?.type === 'YieldExpression' ? parent.parent : null;
                const callee = consumer?.type === 'CallExpression' && consumer.arguments.length === 1 ? consumer.callee : undefined;
                const copy =
                    (consumer?.type === 'SpreadElement' && consumer.parent.type === 'ArrayExpression' && consumer.parent.elements.length === 1) ||
                    Members.is(sourceCode, callee, { Array: ['fromIterable'] }) ||
                    (callee?.type === 'MemberExpression' && Nodes.key(callee) === 'from' && Scopes.isGlobal(sourceCode, callee.object, 'Array'));
                return [
                    noEnd ? [{ node: collected, messageId: 'unbounded' }] : [],
                    !noEnd && next !== undefined && (isOwnFold || Members.is(sourceCode, Nodes.head(fold), { Array: ['head', 'join', 'last', 'reduce'] })) ? [{ node: next.node, messageId: 'folded' }] : [],
                    !noEnd && copy && consumer !== null ? [{ node: consumer, messageId: 'copied' }] : [],
                ];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFoldOverRunCollect };
