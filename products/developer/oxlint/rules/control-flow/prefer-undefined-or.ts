import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Pipes } from '#/ast/pipes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferUndefinedOr = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report an `Option` built from an optional value only to be matched once', recommended: 'recommended' },
        messages: { wrapped: 'The `Option` lives for one match, call `UndefinedOr.match({{value}}, { onUndefined, onDefined })`' },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Option: ['fromUndefinedOr'] })
                    .flatMap((member) => Pipes.applied(sourceCode, member) ?? [])
                    .flatMap(({ node, subject }) => (subject !== undefined && Members.is(sourceCode, Pipes.next(sourceCode, node)?.callee, { Option: ['match'] }) ? [{ node, subject }] : []))
                    .forEach(({ node, subject }) => context.report({ node, messageId: 'wrapped', data: { value: sourceCode.getText(subject) } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferUndefinedOr };
