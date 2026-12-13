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

const unbounded = (sourceCode: SourceCode, stages: readonly ESTree.Node[], seen: ReadonlySet<ESTree.Node> = new Set()): boolean => {
    const [first, ...steps] = stages;
    const source = first === undefined ? undefined : Nodes.unwrap(first);
    const bound = source === undefined ? undefined : Scopes.initializer(sourceCode, source);
    const member = Members.of(sourceCode, Nodes.head(source));
    const [subject, next, options] = source?.type === 'CallExpression' ? source.arguments : [];
    const nested = Pipes.steps(sourceCode, source);
    const forever = (node: ESTree.Node | undefined) => Members.is(sourceCode, node, { Schedule: ['forever'] });
    const once = options?.type === 'ObjectExpression' ? options.properties.findLast((entry) => Nodes.key(entry) === 'once') : undefined;
    const listenerStaysOpen =
        (next !== undefined && options === undefined) ||
        typeof Scopes.value(sourceCode, options)?.value === 'boolean' ||
        (options?.type === 'ObjectExpression' && options.properties.every((entry) => entry.type === 'Property' && Nodes.key(entry) !== undefined && Nodes.key(entry) !== '__proto__') && (once === undefined || (once.type === 'Property' && Nodes.isLiteral(once.value, false))));
    const open =
        source !== undefined &&
        !seen.has(source) &&
        ((nested.length > 0 && unbounded(sourceCode, nested, seen)) ||
            (bound !== undefined && unbounded(sourceCode, [bound], new Set([...seen, source]))) ||
            (member?.module === 'Stream' &&
                ((member.name === 'never' && source.type !== 'CallExpression') ||
                    (source.type === 'CallExpression' &&
                        (['tick', 'iterate'].includes(member.name) ||
                            (member.name === 'fromEventListener' && listenerStaysOpen) ||
                            (member.name === 'fromSchedule' && forever(subject)) ||
                            (member.name === 'range' && Number.isFinite(Scopes.value(sourceCode, subject)?.value) && Scopes.value(sourceCode, next)?.value === Infinity) ||
                            (member.name === 'repeat' && forever(next) && Members.is(sourceCode, Nodes.head(subject), { Stream: ['make', 'succeed'] })) ||
                            (subject !== undefined && ((member.name === 'forever' && Members.is(sourceCode, Nodes.head(subject), { Stream: ['make', 'succeed'] })) || (preserves(sourceCode, member.name, next) && unbounded(sourceCode, [subject], seen)))))))));
    const repeats = steps.findIndex((stage) => Members.is(sourceCode, Nodes.head(stage), { Stream: ['forever'] }) || (stage.type === 'CallExpression' && Members.is(sourceCode, stage.callee, { Stream: ['repeat'] }) && forever(stage.arguments[0])));
    const preserved = (operation: ESTree.Node) => {
        const step = Nodes.unwrap(operation);
        const applied = Members.of(sourceCode, Nodes.head(step));
        return applied?.module === 'Stream' && preserves(sourceCode, applied.name, step.type === 'CallExpression' ? step.arguments[0] : undefined);
    };
    return (open && steps.every(preserved)) || (repeats === 0 && Members.is(sourceCode, Nodes.head(source), { Stream: ['make', 'succeed'] }) && steps.slice(1).every(preserved));
};

const preserves = (sourceCode: SourceCode, operation: string, limit: ESTree.Node | undefined): boolean =>
    PRESERVES_COMPLETION.has(operation) || operation === 'forever' || (operation === 'take' && Scopes.value(sourceCode, limit)?.value === Infinity) || ((operation === 'takeWhile' || operation === 'takeUntil') && Nodes.isLiteral(Nodes.returned(limit), operation === 'takeWhile'));

const deadline = (sourceCode: SourceCode, effect: ESTree.Node): boolean => {
    const next = Pipes.next(sourceCode, effect);
    const [option] = next?.rest ?? [];
    const removal = Members.is(sourceCode, next?.callee, { Effect: ['timeoutOrElse'] }) ? Nodes.property(option, 'duration') : option;
    const indefinite = Scopes.value(sourceCode, removal)?.value === Infinity || Scopes.value(sourceCode, removal)?.value === 'Infinity' || Members.is(sourceCode, removal, { Duration: ['infinity'] });
    return next !== undefined && ((!indefinite && Members.is(sourceCode, next.callee, EFFECT_DEADLINES)) || (Members.of(sourceCode, next.callee)?.module === 'Effect' && deadline(sourceCode, next.node)));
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
                const noEnd = unbounded(sourceCode, at > 0 ? steps.slice(0, at) : argument) && !deadline(sourceCode, collected);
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
