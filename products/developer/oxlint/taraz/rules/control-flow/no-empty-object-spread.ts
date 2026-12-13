import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noEmptyObjectSpread = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Omit optional properties without allocating an empty fallback object',
    messages: { empty: 'Spread the condition and its value with &&, or select the optional fields from their owner. Preserve absent keys' },
    check: {
        SpreadElement: (node) => {
            const choice = node.parent.type === 'ObjectExpression' && node.argument.type === 'ConditionalExpression' ? node.argument : undefined;
            return choice !== undefined && [choice.consequent, choice.alternate].some((arm) => arm.type === 'ObjectExpression' && arm.properties.length === 0) ? [{ node, messageId: 'empty' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noEmptyObjectSpread };
