import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILDERS = new Set(['logic', 'make']);
const ARRAY_METHODS = new Set(['every', 'filter', 'find', 'findIndex', 'findLast', 'findLastIndex', 'flatMap', 'forEach', 'map', 'reduce', 'reduceRight', 'some', 'sort', 'toSorted']);
const EFFECT_ARRAY = { Array: ['every', 'filter', 'filterMap', 'findFirst', 'findLast', 'flatMap', 'forEach', 'map', 'some'] };
const definitionCache = new WeakMap<ESTree.Program, readonly ESTree.Node[]>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const callable = (sourceCode: SourceCode, node: ESTree.Node | null | undefined) => {
    const value = Scopes.origin(sourceCode, node);
    const binding = value?.type === 'Identifier' ? Scopes.resolve(sourceCode, value) : undefined;
    const declaration = Scopes.definition(binding)?.node;
    const unwritten = declaration?.type === 'FunctionDeclaration' && binding?.references.every((reference) => reference.init || !reference.isWrite()) === true ? declaration : undefined;
    return Nodes.isCallable(value) ? value : unwritten;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Components = {
    definitions: (sourceCode: SourceCode): readonly ESTree.Node[] => definitionCache.getOrInsertComputed(sourceCode.ast, () => Members.uses(sourceCode, { Component: ['define'], Html: ['component'], OpenTui: ['component'] })),
    calls: (sourceCode: SourceCode, node: ESTree.Node, { callback, value }: { readonly callback: string; readonly value: ESTree.Node }): readonly ESTree.CallExpression[] =>
        Scopes.uses(sourceCode, node).flatMap((use) => {
            const call = use.parent;
            const method = call?.type === 'CallExpression' && call.callee.type === 'MemberExpression' ? call.callee : undefined;
            const name = Nodes.key(method);
            const receiver = method?.object;
            const parameter = callback === 'parts' && Nodes.isCallable(value) ? value.params[0] : undefined;
            const parts = parameter?.type === 'Identifier' && receiver?.type === 'Identifier' && Scopes.resolve(sourceCode, receiver)?.identifiers.includes(parameter) === true;
            return call?.type === 'CallExpression' &&
                (call.callee === use ||
                    (call.arguments[0] === use && receiver !== undefined && ARRAY_METHODS.has(name ?? '') && Scopes.array(sourceCode, receiver)) ||
                    (call.arguments[1] === use && (Members.is(sourceCode, call.callee, EFFECT_ARRAY) || (name === 'from' && receiver !== undefined && Scopes.isGlobal(sourceCode, receiver, 'Array')))) ||
                    (name === 'part' && parts && call.arguments.at(-1) === use))
                ? [call]
                : [];
        }),
    evaluates: (node: ESTree.Node, render: ESTree.Node, calls: (owner: ESTree.Node) => readonly (ESTree.Node | undefined)[]): boolean => {
        const seek = (site: ESTree.Node, seen: ReadonlySet<ESTree.Node>): boolean => {
            const owner = Nodes.closest(site, Nodes.isCallable);
            return owner === render || (owner !== undefined && !seen.has(owner) && calls(owner).some((call) => call !== undefined && seek(call, new Set([...seen, owner]))));
        };
        return seek(node, new Set());
    },
    callbacks: (sourceCode: SourceCode, names: readonly string[]) =>
        Components.definitions(sourceCode).flatMap((member) => {
            const defined = Nodes.call(member);
            return (defined === undefined ? [] : Scopes.uses(sourceCode, defined)).flatMap((use) => {
                const builder = use.parent;
                const spec = builder?.type === 'MemberExpression' && builder.object === use && BUILDERS.has(Nodes.key(builder) ?? '') ? Nodes.call(builder)?.arguments[0] : undefined;
                return names.flatMap((callback) => {
                    const property = Scopes.property(sourceCode, spec, callback);
                    const value = callable(sourceCode, property);
                    const table = callback === 'update' ? Scopes.origin(sourceCode, property, 'unescaped') : undefined;
                    const handlers =
                        table?.type === 'ObjectExpression'
                            ? [...new Set(table.properties.map(Nodes.key))].flatMap((key) => {
                                  const handler = key === undefined ? undefined : callable(sourceCode, Scopes.property(sourceCode, table, key));
                                  return handler === undefined ? [] : [{ callback, value: handler }];
                              })
                            : [];
                    return value === undefined ? handlers : [{ callback, value }];
                });
            });
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Components };
