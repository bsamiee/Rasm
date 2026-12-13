import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const dispatch = (node: ESTree.Node, { sourceCode }: { readonly sourceCode: SourceCode }) => {
    const subject = Nodes.tagSubject(node);
    const nested = subject?.type === 'MemberExpression' && Nodes.key(subject) === 'reason';
    const input = nested ? subject.object : subject;
    const handler = input?.type === 'Identifier' ? Nodes.closest(node, Nodes.isCallable) : undefined;
    const call = handler?.parent;
    const operation = call?.type === 'CallExpression' && Members.isCore(sourceCode, call.callee, { Effect: ['catch', 'catchAll', 'catchIf'] }) ? call : undefined;
    const argument = operation?.arguments.at(-1);
    const conditional = Members.of(sourceCode, operation?.callee)?.name === 'catchIf';
    const selected = conditional && handler !== undefined && operation?.arguments.at(-2) === handler && Nodes.returned(handler) === node && node.type === 'BinaryExpression' && node.operator === '===';
    const parameter = handler?.params[0];
    const binding = input === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, input))?.name;
    const unpacked = parameter?.type === 'ObjectPattern' && parameter.properties.some((field) => field.type === 'Property' && Nodes.key(field) === 'reason' && field.value === binding);
    return handler !== undefined && (selected || (!conditional && argument === handler)) && binding !== undefined && (parameter === binding || unpacked) ? [{ node, messageId: nested || unpacked ? ('reason' as const) : ('tag' as const) }] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferTaggedHandler = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Select tagged failures through Effect error handlers',
    messages: {
        tag: 'Select the error with Effect.catchTag or Effect.catchTags and preserve the fallback for other failures',
        reason: 'Select the nested error with Effect.catchReason or Effect.catchReasons and preserve unmatched reasons',
    },
    check: { BinaryExpression: dispatch, SwitchStatement: dispatch },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferTaggedHandler };
