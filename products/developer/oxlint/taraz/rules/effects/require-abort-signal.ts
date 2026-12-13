import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEADLINES = { Effect: ['timeout', 'timeoutOption', 'timeoutOrElse'] };
const TRANSPARENT = { Effect: ['as', 'asVoid', 'map', 'mapError', 'tap'] };
const OPTIONS = new Map([
    ['fs/promises', new Map([['readFile', 1]])],
    [
        'timers/promises',
        new Map([
            ['setTimeout', 2],
            ['setImmediate', 1],
        ]),
    ],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const platform = (sourceCode: SourceCode, node: ESTree.Node, name: string): boolean => Scopes.isGlobal(sourceCode, node, name) || (node.type === 'MemberExpression' && Nodes.key(node) === name && (Scopes.isGlobal(sourceCode, node.object, 'globalThis') || Scopes.isGlobal(sourceCode, node.object, 'window')));

const signalField = (sourceCode: SourceCode, expression: ESTree.Node | undefined): ESTree.Node | null | undefined => {
    const argument = expression === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, expression) ?? expression);
    const staticValue = Scopes.value(sourceCode, argument);
    const field = argument?.type === 'ObjectExpression' ? argument.properties.findLast((property) => property.type === 'SpreadElement' || Nodes.key(property) === 'signal' || Nodes.key(property) === undefined) : undefined;
    const value = field?.type === 'Property' && field.kind === 'init' && Nodes.key(field) === 'signal' ? field.value : undefined;
    const empty = Scopes.value(sourceCode, value);
    const omitted = argument === undefined || (staticValue !== undefined && (staticValue.value === undefined || staticValue.value === null || typeof staticValue.value === 'string'));
    return omitted || (argument.type === 'ObjectExpression' && (field === undefined || (empty !== undefined && (empty.value === null || empty.value === undefined)))) ? null : value;
};

const requestSignal = (sourceCode: SourceCode, target: ESTree.Node | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): ESTree.Node | null | undefined => {
    const request = target === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, target) ?? target);
    const isRequest = request?.type === 'NewExpression' && platform(sourceCode, request.callee, 'Request');
    const field = isRequest ? signalField(sourceCode, request.arguments[1]) : undefined;
    const binding = request?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, request))?.name : undefined;
    const namedUrl = binding !== undefined && 'typeAnnotation' in binding && binding.typeAnnotation?.typeAnnotation.type === 'TSStringKeyword';
    const isUrl = request?.type === 'TemplateLiteral' || typeof Scopes.value(sourceCode, request)?.value === 'string' || namedUrl || (request?.type === 'NewExpression' && platform(sourceCode, request.callee, 'URL'));
    const inherited = isUrl ? null : field;
    return isRequest && field === null && !seen.has(request) ? requestSignal(sourceCode, request.arguments[0], new Set([...seen, request])) : inherited;
};

const deadline = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const next = Pipes.next(sourceCode, node);
    const callee = Nodes.head(next?.callee);
    return Members.is(sourceCode, callee, DEADLINES) || (next !== undefined && Members.is(sourceCode, callee, TRANSPARENT) && deadline(sourceCode, next.node));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireAbortSignal = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Require supported Promise APIs to observe the signal from the owning Effect',
    messages: {
        dropped: 'Pass the Effect callback’s `AbortSignal` to this `{{name}}` call so interruption cancels its work.',
        defaulted: 'Declare an ordinary first parameter without a default so Effect supplies a signal to `{{name}}`.',
        timeout: 'The Effect timeout stops waiting for this `{{name}}` call. Pass its callback’s `AbortSignal` to cancel the operation.',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['promise', 'tryPromise'] }).flatMap((member) => {
                const bridge = Nodes.call(member);
                const [argument] = bridge?.arguments ?? [];
                const slot = argument === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, argument) ?? argument);
                const body = Nodes.isCallable(slot) ? slot : Nodes.property(slot, 'try');
                const timed = bridge !== undefined && deadline(sourceCode, bridge);
                const parameter = Nodes.isCallable(body) ? body.params.find((held) => held.type !== 'Identifier' || held.name !== 'this') : undefined;
                const given = parameter?.type === 'RestElement' ? parameter.argument : parameter;
                const binding = given?.type === 'AssignmentPattern' ? given.left : given;
                const reads = Scopes.declared(sourceCode, binding)?.references.filter((held) => held.isRead()) ?? [];
                return bridge === undefined || !Nodes.isCallable(body) || body.body === null
                    ? []
                    : Nodes.all(sourceCode, body.body, { matches: Nodes.is('CallExpression'), enters: (node) => !Nodes.isCallable(node) && !Nodes.isClass(node) })
                          .filter(Nodes.is('CallExpression'))
                          .flatMap((node) => {
                              const isFetch = platform(sourceCode, node.callee, 'fetch');
                              const operation = isFetch ? undefined : Scopes.imported(sourceCode, node.callee);
                              const nodeOptions = operation === undefined ? undefined : OPTIONS.get(operation.source.replace(/^node:/u, ''))?.get(operation.name);
                              const index = isFetch ? 1 : nodeOptions;
                              const name = isFetch ? 'fetch' : operation?.name;
                              const options = index === undefined ? undefined : signalField(sourceCode, node.arguments[index]);
                              const signal = options === null && isFetch ? requestSignal(sourceCode, node.arguments[0]) : options;
                              const supplied = signal === null || signal === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, signal) ?? signal);
                              const forwarded = supplied !== undefined && reads.some(({ identifier }) => Nodes.contains(supplied, identifier));
                              const missingMessage = timed ? 'timeout' : 'dropped';
                              const messageId = (parameter?.type === 'AssignmentPattern' || parameter?.type === 'RestElement') && forwarded ? 'defaulted' : missingMessage;
                              const missing = signal === null || (signal !== undefined && timed && reads.length === 0);
                              return name !== undefined && (missing || messageId === 'defaulted') && !node.arguments.some(Nodes.is('SpreadElement')) ? [{ node, messageId, data: { name } }] : [];
                          });
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireAbortSignal };
