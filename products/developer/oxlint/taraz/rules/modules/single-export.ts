import { Exports } from '#/ast/exports';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report distinct runtime names for a single module',
    messages: { second: '`{{name}}` adds a second export beside `{{first}}`. Keep the implementation private and let the owner provide its behavior' },
    check: {
        Program: (_, { sourceCode }) => {
            const declared = Exports.list(sourceCode);
            const first = declared[0]?.name;
            return first === undefined || declared.length === 1
                ? []
                : Map.groupBy(declared, ({ name }) => name)
                      .entries()
                      .drop(1)
                      .flatMap(([name, [entry]]) => (entry === undefined ? [] : [{ node: entry.node, messageId: 'second' as const, data: { name, first } }]))
                      .toArray();
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExport };
