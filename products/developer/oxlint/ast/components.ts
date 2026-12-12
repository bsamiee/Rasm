import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILDERS = new Set(['logic', 'make']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Components = {
    definitions: (sourceCode: SourceCode): readonly ESTree.Node[] => Members.uses(sourceCode, { Component: ['define'], Html: ['component'], OpenTui: ['component'] }),
    callbacks: (sourceCode: SourceCode, names: readonly string[]): readonly { readonly callback: string; readonly value: ESTree.Node }[] =>
        Components.definitions(sourceCode).flatMap((member) => {
            const builder = member.parent?.parent;
            const spec = BUILDERS.has(Nodes.key(builder) ?? '') && builder?.parent?.type === 'CallExpression' ? builder.parent.arguments[0] : undefined;
            return names.flatMap((callback) => {
                const value = Nodes.property(spec, callback);
                return value === undefined ? [] : [{ callback, value }];
            });
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Components };
