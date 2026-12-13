import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferSchemaTag = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Derive a literal constructor default from its schema',
    messages: { tag: 'Schema.tag supplies the literal and its constructor default together. Keep any decoding default on the resulting schema' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Schema: ['Literal'] }).flatMap((member) => {
                const literal = Nodes.call(member);
                const value = literal?.arguments.length === 1 ? Scopes.value(sourceCode, literal.arguments[0])?.value : undefined;
                const next = literal === undefined ? undefined : Pipes.next(sourceCode, literal);
                const step = next !== undefined && Members.isCore(sourceCode, next.callee, { Schema: ['withDecodingDefaultKey'] }) ? Pipes.next(sourceCode, next.node) : next;
                const effect = step?.rest.length === 1 && Members.isCore(sourceCode, step.callee, { Schema: ['withConstructorDefault'] }) ? step.rest[0] : undefined;
                const fallback = effect?.type === 'CallExpression' && effect.arguments.length === 1 && Members.isCore(sourceCode, effect.callee, { Effect: ['succeed'] }) ? Scopes.value(sourceCode, effect.arguments[0])?.value : undefined;
                return literal !== undefined && Members.isCore(sourceCode, member, { Schema: ['Literal'] }) && value !== undefined && value !== null && Object.is(value, fallback) ? [{ node: literal, messageId: 'tag' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferSchemaTag };
