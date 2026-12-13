import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FOLDS = new Set(['at', 'join', 'reduce']);
const PRESERVES_LENGTH = new Set(['as', 'drop', 'dropRight', 'filter', 'filterMap', 'map', 'rechunk', 'scan']);
const EFFECT_DEADLINES = { Effect: ['timeout', 'timeoutOption', 'timeoutOrElse', 'race', 'raceFirst'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const copy = (sourceCode: SourceCode, node: ESTree.Node, value: ESTree.Node): boolean => {
    const { parent } = node;
    const call = parent?.type === 'CallExpression' && parent.arguments.length === 1 && parent.arguments[0] === value ? parent : undefined;
    const callee = call?.callee;
    return (
        (node.type === 'SpreadElement' && parent?.type === 'ArrayExpression' && parent.elements.length === 1) ||
        Members.is(sourceCode, callee, { Array: ['fromIterable'] }) ||
        (callee?.type === 'MemberExpression' && Nodes.key(callee) === 'from' && callee.object.type === 'Identifier' && callee.object.name === 'Array' && Scopes.definition(Scopes.resolve(sourceCode, callee.object)) === undefined)
    );
};

const terminal = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node =>
    node.parent !== null && Pipes.steps(sourceCode, node.parent).at(-1) === node ? terminal(sourceCode, node.parent) : node;

const unbounded = (sourceCode: SourceCode, stages: readonly ESTree.Node[], seen: ReadonlySet<ESTree.Node> = new Set()): boolean => {
    const [first, ...steps] = stages;
    const source = first === undefined ? undefined : Nodes.unwrap(first);
    const bound = source === undefined || seen.has(source) ? undefined : Scopes.initializer(sourceCode, source);
    const member = Members.of(sourceCode, Nodes.head(source));
    const [subject, ...rest] = source?.type === 'CallExpression' ? source.arguments : [];
    const nested = Pipes.steps(sourceCode, source);
    const open = source !== undefined && !seen.has(source) && (
        nested.length > 0 ? unbounded(sourceCode, nested, seen)
        : bound !== undefined ? unbounded(sourceCode, [bound], new Set([...seen, source]))
        : member?.module === 'Stream' && (
            source.type === 'CallExpression' && ['tick', 'iterate'].includes(member.name)
            || member.name === 'never' && source.type !== 'CallExpression'
            || source.type === 'CallExpression' && member.name === 'fromEventListener' && (
                rest.length === 1 ||
                typeof Scopes.value(sourceCode, rest[1])?.value === 'boolean' ||
                rest[1]?.type === 'ObjectExpression' && rest[1].properties.every((entry) => entry.type === 'Property' && Nodes.key(entry) !== undefined) && (
                    Nodes.property(rest[1], 'once') === undefined ||
                    Nodes.isLiteral(Nodes.property(rest[1], 'once'), false)
                )
            )
            || source.type === 'CallExpression' && subject !== undefined && (preserves(sourceCode, member.name, rest) && unbounded(sourceCode, [subject], seen))
        )
    );
    return open && steps.every((operation) => {
        const step = Nodes.unwrap(operation);
        const member = Members.of(sourceCode, Nodes.head(step));
        return member?.module === 'Stream' && preserves(sourceCode, member.name, step.type === 'CallExpression' ? step.arguments : []);
    });
};

const preserves = (sourceCode: SourceCode, operation: string, [limit]: readonly ESTree.Node[]): boolean =>
    PRESERVES_LENGTH.has(operation) ||
    (operation === 'take' && Scopes.value(sourceCode, limit)?.value === Infinity) ||
    ((operation === 'takeWhile' || operation === 'takeUntil') && Nodes.isLiteral(Nodes.returned(limit), operation === 'takeWhile'));

const deadline = (sourceCode: SourceCode, effect: ESTree.Node): boolean => {
    const next = Pipes.next(sourceCode, effect);
    return next !== undefined && (Members.is(sourceCode, next.callee, EFFECT_DEADLINES) || (Members.of(sourceCode, next.callee)?.module === 'Effect' && deadline(sourceCode, next.node)));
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
                const prefix = at > 0 ? steps.slice(0, at) : collected.type === 'CallExpression' ? collected.arguments.slice(0, 1) : [];
                const parent = terminal(sourceCode, collected).parent;
                const readValue = parent?.type === 'YieldExpression' ? parent : undefined;
                const copyNode = readValue?.parent?.type === 'SpreadElement' ? readValue.parent : readValue;
                return unbounded(sourceCode, prefix) && !deadline(sourceCode, collected)
                    ? [{ node: collected, messageId: 'unbounded' }]
                    : [
                          next !== undefined && (isOwnFold || Members.is(sourceCode, Nodes.head(fold), { Array: ['head', 'join', 'last', 'reduce'] })) ? [{ node: next.node, messageId: 'folded' }] : [],
                          readValue !== undefined && copyNode !== undefined && copy(sourceCode, copyNode, readValue) ? [{ node: copyNode, messageId: 'copied' }] : [],
                      ];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFoldOverRunCollect };
