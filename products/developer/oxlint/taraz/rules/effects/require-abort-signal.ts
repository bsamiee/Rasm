import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = new Map([
    ['fs/promises', new Map([['readFile', 1]])],
    [
        'timers/promises',
        new Map([
            ['setTimeout', 2],
            ['setImmediate', 1],
            ['wait', 1],
        ]),
    ],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const signalField = (sourceCode: SourceCode, expression: ESTree.Node | undefined): ESTree.Node | null | undefined => {
    const argument = Scopes.value(sourceCode, expression);
    const signal = Scopes.property(sourceCode, expression, 'signal');
    const value = Scopes.value(sourceCode, signal);
    const omitted = expression === undefined || (argument !== undefined && (argument.value === null || argument.value === undefined || typeof argument.value === 'string'));
    return omitted || (value !== undefined && value.value === undefined) ? null : signal;
};

const requestSignal = (sourceCode: SourceCode, input: ESTree.Node | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): ESTree.Node | null | undefined => {
    const request = Scopes.origin(sourceCode, input);
    const constructor = request?.type === 'NewExpression' ? Scopes.origin(sourceCode, request.callee) : undefined;
    const reference = request?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, request))?.name : undefined;
    const namedUrl = reference !== undefined && 'typeAnnotation' in reference && reference.typeAnnotation?.typeAnnotation.type === 'TSStringKeyword';
    const isUrl = request?.type === 'TemplateLiteral' || typeof Scopes.value(sourceCode, request)?.value === 'string' || namedUrl || (constructor !== undefined && Scopes.isGlobal(sourceCode, constructor, 'URL'));
    const options = request?.type === 'NewExpression' && constructor !== undefined && Scopes.isGlobal(sourceCode, constructor, 'Request') ? signalField(sourceCode, request.arguments[1]) : undefined;
    const inherited = options === null && request?.type === 'NewExpression' && !seen.has(request) ? requestSignal(sourceCode, request.arguments[0], new Set([...seen, request])) : options;
    return isUrl ? null : inherited;
};

const effectiveSignal = (sourceCode: SourceCode, node: ESTree.Node | null | undefined): ESTree.Node | undefined => {
    const origin = Scopes.origin(sourceCode, node);
    return origin?.type === 'SequenceExpression' ? effectiveSignal(sourceCode, origin.expressions.at(-1)) : origin;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireAbortSignal = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Require supported Promise APIs to observe the signal from the owning Effect',
    messages: {
        dropped: 'Pass the Effect callback’s `AbortSignal` to this `{{name}}` call so interruption cancels its work.',
        defaulted: 'Declare an ordinary first parameter without a default so Effect supplies a signal to `{{name}}`.',
        timeout: 'A timeout or winning peer can stop waiting for `{{name}}` while its work continues. Pass the Effect callback’s `AbortSignal` to cancel the operation.',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['promise', 'tryPromise'] }).flatMap((member) => {
                const bridge = Nodes.call(member);
                const slot = bridge?.arguments[0];
                const evaluate = Scopes.origin(sourceCode, slot);
                const callback = Nodes.isCallable(evaluate) || evaluate?.type === 'Identifier' ? evaluate : Scopes.origin(sourceCode, Scopes.property(sourceCode, slot, 'try'));
                const body = callback?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, callback))?.node : callback;
                const cancellable = bridge !== undefined && Pipes.canCancel(sourceCode, bridge);
                const parameter = Nodes.isCallable(body) ? body.params.find((held) => held.type !== 'Identifier' || held.name !== 'this') : undefined;
                const given = parameter?.type === 'RestElement' ? parameter.argument : parameter;
                const binding = given?.type === 'AssignmentPattern' ? given.left : given;
                const reads = Scopes.declared(sourceCode, binding)?.references.filter((held) => held.isRead()) ?? [];
                return bridge === undefined || !Nodes.isCallable(body) || body.body === null
                    ? []
                    : Nodes.all(sourceCode, body.body, { matches: Nodes.is('CallExpression'), enters: (node) => !Nodes.isCallable(node) && !Nodes.isClass(node) })
                          .filter(Nodes.is('CallExpression'))
                          .flatMap((node) => {
                              const callee = Scopes.origin(sourceCode, node.callee);
                              const isFetch = callee !== undefined && Scopes.isGlobal(sourceCode, callee, 'fetch');
                              const operation = isFetch || callee === undefined ? undefined : Scopes.imported(sourceCode, callee);
                              const receiver = callee?.type === 'MemberExpression' ? Scopes.origin(sourceCode, callee.object) : undefined;
                              const namespace = operation === undefined && receiver !== undefined ? Scopes.imported(sourceCode, receiver) : undefined;
                              const module = (operation ?? namespace)?.source.replace(/^node:/u, '');
                              const promises = namespace?.name === 'promises' && module === 'fs';
                              const scheduler = namespace?.name === 'scheduler' && module === 'timers/promises';
                              const importedName = operation?.name ?? (promises || scheduler ? Nodes.key(callee) : undefined);
                              const nodeOptions = module === undefined || importedName === undefined ? undefined : OPTIONS.get(promises ? 'fs/promises' : module)?.get(importedName);
                              const index = isFetch ? 1 : nodeOptions;
                              const name = isFetch ? 'fetch' : importedName;
                              const options = index === undefined ? undefined : signalField(sourceCode, node.arguments[index]);
                              const signal = options === null && isFetch ? requestSignal(sourceCode, node.arguments[0]) : options;
                              const supplied = effectiveSignal(sourceCode, signal);
                              const forwarded = supplied !== undefined && reads.some(({ identifier }) => Nodes.contains(supplied, identifier));
                              const factory = supplied?.type === 'CallExpression' && supplied.callee.type === 'MemberExpression' ? supplied.callee : undefined;
                              const standalone = factory !== undefined && Nodes.key(factory) === 'timeout' && Scopes.isGlobal(sourceCode, factory.object, 'AbortSignal');
                              const missing = signal === null || Scopes.value(sourceCode, supplied)?.value === null;
                              const uncancelled = missing || (signal !== undefined && (!forwarded || standalone));
                              const timeout = cancellable ? 'timeout' : 'dropped';
                              const messageId = (parameter?.type === 'AssignmentPattern' || parameter?.type === 'RestElement') && forwarded ? 'defaulted' : timeout;
                              return name !== undefined && (missing || (cancellable && uncancelled) || messageId === 'defaulted') && !node.arguments.some(Nodes.is('SpreadElement')) ? [{ node, messageId, data: { name } }] : [];
                          });
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireAbortSignal };
