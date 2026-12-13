import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALLBACKS = { Array: ['forEach', 'map', 'match'], Iterable: ['forEach'], Option: ['flatMap', 'map', 'match', 'tap'], Result: ['flatMap', 'map', 'match', 'tap'], UndefinedOr: ['map', 'match'] };
const BRANCHES = new Map([
    ['Array', ['onEmpty', 'onNonEmpty']],
    ['Option', ['onNone', 'onSome']],
    ['Result', ['onFailure', 'onSuccess']],
    ['UndefinedOr', ['onUndefined', 'onDefined']],
]);
const LAZY = { Console: ['debug', 'error', 'info', 'log', 'warn'], Effect: ['callback', 'die', 'fail', 'failSync', 'gen', 'log', 'logDebug', 'logError', 'logInfo', 'logWarning', 'promise', 'sleep', 'succeed', 'suspend', 'sync', 'try', 'tryPromise'] };
const COMPOSED = { Effect: ['andThen', 'as', 'catch', 'catchCause', 'catchTag', 'ensuring', 'flatMap', 'map', 'onExit', 'provide', 'retry', 'tap', 'when', 'withSpan'] };
const UNARY = { Effect: ['asVoid', 'scoped'] };
const SUSPENDED = { Effect: ['interrupt', 'never'] };
const PURE = { Function: ['constFalse', 'constNull', 'constTrue', 'constUndefined', 'constVoid', 'identity'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const outcome = (sourceCode: SourceCode, arm: ESTree.Node | null | undefined): 'effect' | 'value' | undefined => {
    const origin = Scopes.origin(sourceCode, arm);
    const binding = origin?.type === 'Identifier' ? Scopes.resolve(sourceCode, origin) : undefined;
    const definition = binding?.references.every((reference) => !reference.isWrite()) === true ? Scopes.definition(binding)?.node : undefined;
    const callable = definition?.type === 'FunctionDeclaration' ? definition : origin;
    const captures = callable?.type === 'CallExpression' && Members.isCore(sourceCode, callable.callee, { Function: ['constant'] });
    const returned = Nodes.returned(callable) ?? (captures ? callable.arguments[0] : undefined);
    const parameter = returned?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, returned)) : undefined;
    const synchronous = Nodes.isCallable(callable) && !callable.async && !callable.generator;
    const bare = synchronous && callable.params.every(({ type }) => type === 'Identifier');
    const returnsEffect = (result: ESTree.Node): boolean =>
        Nodes.has(sourceCode, Nodes.unwrap(result), {
            matches: (value) => {
                const call = value.type === 'CallExpression' ? value : undefined;
                const last = Pipes.steps(sourceCode, value).at(-1);
                const composed = call !== undefined && (call.arguments.length > 1 || call.callee.type === 'CallExpression') && Members.isCore(sourceCode, Nodes.head(call), COMPOSED);
                return Members.isCore(sourceCode, value, SUSPENDED) || Members.isCore(sourceCode, call?.callee, LAZY) || Members.isCore(sourceCode, call?.callee, UNARY) || composed || Members.isCore(sourceCode, last, UNARY) || (last?.type === 'CallExpression' && Members.isCore(sourceCode, last.callee, COMPOSED));
            },
            enters: (child) => (child.parent?.type === 'ConditionalExpression' && child.parent.test !== child) || (child.parent?.type === 'SequenceExpression' && child.parent.expressions.at(-1) === child) || (child.parent !== null && Nodes.unwrap(child.parent) === child),
        });
    const body = synchronous ? callable.body : undefined;
    const lazy =
        ((synchronous || captures) && returned !== undefined && returnsEffect(returned)) ||
        (returned === undefined &&
            body?.type === 'BlockStatement' &&
            Nodes.has(sourceCode, body, {
                matches: (child) => child.type === 'ReturnStatement' && child.argument !== null && returnsEffect(child.argument),
                enters: (child) => !Nodes.isCallable(child) && !Nodes.isClass(child) && (child.type !== 'TryStatement' || child.finalizer === null),
            }));
    const effect = Members.isCore(sourceCode, callable, LAZY) || lazy ? 'effect' : undefined;
    const pure =
        Members.isCore(sourceCode, callable, PURE) ||
        captures ||
        (bare && (returned?.type === 'Literal' || (returned !== undefined && Scopes.isGlobal(sourceCode, returned, 'undefined')) || (parameter?.type === 'Parameter' && parameter.node === callable) || (callable.body?.type === 'BlockStatement' && callable.body.body.length === 0)));
    return effect ?? (pure ? 'value' : undefined);
};

const discarded = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const output = Pipes.result(sourceCode, node);
    const { parent } = output;
    return (
        parent?.type === 'ExpressionStatement' ||
        (parent?.type === 'UnaryExpression' && parent.operator === 'void') ||
        (parent?.type === 'SequenceExpression' && (parent.expressions.at(-1) !== output || discarded(sourceCode, parent))) ||
        (parent !== null && Nodes.unwrap(parent) === output && discarded(sourceCode, parent))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDiscardedBranch = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a synchronous callback whose computed value or lazy effect is discarded',
    messages: {
        effect: 'This callback discards an unevaluated Effect. Compose the returned effects or sequence the work with `Effect.forEach`',
        value: 'This computation discards every branch value. Remove the unused projection and preserve any eager input evaluation',
    },
    check: {
        CallExpression: (node, { sourceCode }) => {
            const {
                callee,
                arguments: [callback],
            } = node;
            return callee.type === 'MemberExpression' && Nodes.key(callee) === 'forEach' && !Members.is(sourceCode, callee, CALLBACKS) && Scopes.array(sourceCode, callee.object) && outcome(sourceCode, callback) === 'effect' ? [{ node, messageId: 'effect' }] : [];
        },
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, CALLBACKS).flatMap((member) => {
                const step = Pipes.applied(sourceCode, member);
                const declared = Members.of(sourceCode, member);
                const dropped = step !== undefined && discarded(sourceCode, step.node);
                const tap = declared?.name === 'tap' || declared?.name === 'forEach';
                const handlers = declared?.name === 'match' ? BRANCHES.get(declared.module)?.map((name) => Scopes.property(sourceCode, step?.rest[0], name)) : [step?.rest[0]];
                const outputs = step?.rest.length === 1 && (dropped || tap) && Members.isCore(sourceCode, member, CALLBACKS) ? handlers?.map((arm) => outcome(sourceCode, arm)) : undefined;
                const effect = outputs?.includes('effect') === true ? 'effect' : undefined;
                const messageId = effect ?? (dropped && outputs?.every((each) => each === 'value') === true ? 'value' : undefined);
                return step !== undefined && messageId !== undefined ? [{ node: step.node, messageId }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDiscardedBranch };
