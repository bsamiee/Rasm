import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const selection = (sourceCode: SourceCode, node: ESTree.Node, branch = false): ESTree.Expression | undefined => {
    const pair = node.type === 'LogicalExpression' && node.operator === '||' ? node : undefined;
    const left = pair === undefined ? undefined : selection(sourceCode, pair.left);
    const right = pair === undefined ? undefined : selection(sourceCode, pair.right);
    const same = left !== undefined && right !== undefined && Nodes.equal(sourceCode, left, right);
    const equality = node.type === 'BinaryExpression' && (node.operator === '===' || (branch && node.operator === '!==')) && [node.left, node.right].some((value) => value.type === 'Literal' && typeof value.value === 'string');
    const single = equality ? Nodes.tagSubject(node) : undefined;
    return same ? left : single;
};

const dispatch = (node: ESTree.Node, { sourceCode }: { readonly sourceCode: SourceCode }) => {
    const control = node.type === 'SwitchStatement' || ((node.parent?.type === 'IfStatement' || node.parent?.type === 'ConditionalExpression') && node.parent.test === node);
    const tagged = node.type === 'SwitchStatement' && node.cases.some(({ test }) => test?.type === 'Literal' && typeof test.value === 'string');
    const subject = tagged ? Nodes.tagSubject(node) : selection(sourceCode, node, control);
    const nested = subject?.type === 'MemberExpression' && Nodes.key(subject) === 'reason';
    const input = nested ? subject.object : subject;
    const handler = input?.type === 'Identifier' ? Nodes.closest(node, Nodes.isCallable) : undefined;
    const call = handler?.parent;
    const operation = call?.type === 'CallExpression' && Members.isCore(sourceCode, call.callee, { Effect: ['catch', 'catchIf'] }) ? call : undefined;
    const argument = operation?.arguments.at(-1);
    const conditional = Members.of(sourceCode, operation?.callee)?.name === 'catchIf';
    const selected = conditional && handler !== undefined && operation?.arguments.at(-2) === handler && Nodes.returned(handler) === node;
    const parameter = handler?.params[0];
    const binding = input === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, input))?.name;
    const unpacked = parameter?.type === 'ObjectPattern' && parameter.properties.some((field) => field.type === 'Property' && Nodes.key(field) === 'reason' && field.value === binding);
    return handler !== undefined && (selected || (control && !conditional && argument === handler)) && binding !== undefined && (parameter === binding || unpacked) ? [{ node, messageId: nested || unpacked ? ('reason' as const) : ('tag' as const) }] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferTaggedHandler = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Select tagged failures through Effect error handlers',
    messages: {
        tag: 'Select the error with Effect.catchTag or Effect.catchTags and preserve the fallback for other failures',
        reason: 'Select the nested error with Effect.catchReason or Effect.catchReasons and preserve unmatched reasons',
    },
    check: { BinaryExpression: dispatch, LogicalExpression: dispatch, SwitchStatement: dispatch },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferTaggedHandler };
