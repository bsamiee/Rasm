import type { ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const singleExport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report public names that belong to separate module concepts',
    messages: { second: '`{{name}}` adds a second export beside `{{first}}`. Keep the implementation private and let the owner provide its behavior' },
    check: {
        Program: (_, { sourceCode }) => {
            const exports = Exports.list(sourceCode);
            const groups = Map.groupBy(exports.length < 2 ? [] : exports, ({ name }) => name);
            const owned = Array.from(groups.values(), (group) => group.find(({ typeOnly }) => !typeOnly) ?? group[0]).filter((entry) => entry !== undefined);
            const related = new Map<(typeof owned)[number], ReadonlySet<ESTree.Node>>();
            const contract = (entry: (typeof owned)[number]) =>
                related.getOrInsertComputed(entry, ({ name }) => {
                    const reached = new Set<ESTree.Node>();
                    const visit = (node: ESTree.Node): void => {
                        reached.add(node);
                        const initializer = node.type === 'VariableDeclarator' ? node.init : node;
                        const hidden = Nodes.isCallable(initializer) && (initializer.returnType ?? null) !== null ? initializer.body : null;
                        Iterator.from(Scopes.references(sourceCode, node))
                            .filter(({ identifier }) => hidden === null || !Nodes.contains(hidden, identifier))
                            .flatMap(({ resolved }) => (resolved !== null && Scopes.isModuleLevel(resolved) ? resolved.defs : []))
                            .map(({ node: next }) => next)
                            .filter((next) => !reached.has(next))
                            .forEach(visit);
                    };
                    Iterator.from(groups.get(name) ?? [])
                        .flatMap(({ declared, binding }) => binding?.defs.map(({ node }) => node) ?? (declared === undefined ? [] : [declared]))
                        .filter((node) => !reached.has(node))
                        .forEach(visit);
                    return reached;
                });
            const primary = owned.find(({ typeOnly }) => !typeOnly) ?? owned.find((entry) => owned.every(({ declared }) => declared !== undefined && contract(entry).has(declared))) ?? owned[0];
            return primary === undefined
                ? []
                : owned.flatMap(({ name, node, typeOnly, declared, binding }) => {
                      const companion = typeOnly && ((binding !== undefined && binding === primary.binding) || (declared !== undefined && contract(primary).has(declared)));
                      return name === primary.name || companion ? [] : [{ node, messageId: 'second' as const, data: { name, first: primary.name } }];
                  });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { singleExport };
