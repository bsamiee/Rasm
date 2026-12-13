import { Exports } from '#/ast/exports';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report distinct runtime names for a single module',
    messages: { second: '`{{name}}` adds a second export beside `{{first}}`. Keep the implementation private and let the owner provide its behavior' },
    check: {
        Program: (_, { sourceCode }) => {
            const [first, ...rest] = Map.groupBy(Exports.list(sourceCode), ({ name }) => name)
                .entries()
                .toArray();
            return rest.flatMap(([name, [entry]]) => (entry === undefined ? [] : [{ node: entry.node, messageId: 'second', data: { name, first: first?.[0] ?? name } }]));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExport };
