import type { Definition, ESTree, Reference, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Static = { readonly value: string | number | boolean | null | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const indexes = new WeakMap<ESTree.Program, ReadonlyMap<ESTree.Node, Reference>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const index = ({ ast, scopeManager }: SourceCode): ReadonlyMap<ESTree.Node, Reference> => indexes.getOrInsertComputed(ast, () => new Map(scopeManager.scopes.flatMap(({ references }) => references.map((reference) => [reference.identifier, reference]))));

const evaluate = (sourceCode: SourceCode, node: ESTree.Node, seen: ReadonlySet<ESTree.Node>): Static | undefined => {
    const held = Nodes.unwrap(node);
    return seen.has(held) ? undefined : READERS[held.type]?.(sourceCode, held, new Set([...seen, held]));
};

const READERS: Partial<Record<ESTree.Node['type'], (sourceCode: SourceCode, node: ESTree.Node, seen: ReadonlySet<ESTree.Node>) => Static | undefined>> = {
    Literal: (_sourceCode, node) => (node.type === 'Literal' && !('regex' in node) && !('bigint' in node) ? { value: node.value } : undefined),
    TemplateLiteral: (_sourceCode, node) => {
        const cooked = node.type === 'TemplateLiteral' && node.expressions.length === 0 ? node.quasis[0]?.value.cooked : undefined;
        return cooked === undefined || cooked === null ? undefined : { value: cooked };
    },
    UnaryExpression: (sourceCode, node, seen) => {
        const operand = node.type === 'UnaryExpression' && node.operator === '-' ? evaluate(sourceCode, node.argument, seen)?.value : undefined;
        return typeof operand === 'number' ? { value: -operand } : undefined;
    },
    Identifier: (sourceCode, node, seen) => {
        const variable = Scopes.resolve(sourceCode, node);
        const definition = Scopes.definition(variable);
        const declarator = definition?.node.type === 'VariableDeclarator' && definition.node.parent.type === 'VariableDeclaration' && definition.node.parent.kind === 'const' ? definition.node : undefined;
        const init = declarator?.init ?? undefined;
        const bound = init === undefined ? undefined : evaluate(sourceCode, init, seen);
        return variable === undefined && Nodes.isUndefined(node) ? { value: undefined } : bound;
    },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Scopes = {
    binds: (scope: Scope | null, name: string): boolean => scope !== null && ((scope.set.get(name)?.defs.length ?? 0) > 0 || Scopes.binds(scope.upper, name)),
    resolve: (sourceCode: SourceCode, node: ESTree.Node): Variable | undefined => index(sourceCode).get(node)?.resolved ?? undefined,
    declared: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Variable | undefined => (node?.type === 'Identifier' ? sourceCode.getScope(node).set.get(node.name) : undefined),
    reads: (variable: Variable | undefined): readonly ESTree.Node[] => (variable?.references ?? []).filter(({ init }) => !init).map(({ identifier }) => identifier),
    definition: (variable: Variable | undefined): Definition | undefined => variable?.defs.find(({ node }) => node.type !== 'TSTypeAliasDeclaration' && node.type !== 'TSInterfaceDeclaration') ?? variable?.defs[0],
    value: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Static | undefined => (node === null || node === undefined ? undefined : evaluate(sourceCode, node, new Set())),
    isModuleLevel: ({ scope }: Variable): boolean => scope.type === 'module' || scope.type === 'global',
    isClosed: (sourceCode: SourceCode, node: ESTree.Node): boolean =>
        !Nodes.isSuspended(sourceCode, node) && Scopes.references(sourceCode, node).every(({ resolved }) => resolved === null || Scopes.isModuleLevel(resolved) || resolved.identifiers.every((identifier) => Nodes.contains(node, identifier))),
    isUnread: (sourceCode: SourceCode, callable: ESTree.Function | ESTree.ArrowFunctionExpression): boolean =>
        sourceCode
            .getDeclaredVariables(callable)
            .filter(({ defs }) => defs.some(({ type }) => type === 'Parameter'))
            .every(({ references }) => references.every((reference) => !reference.isRead())),
    references: (sourceCode: SourceCode, node: ESTree.Node): readonly Reference[] =>
        index(sourceCode)
            .values()
            .filter(({ identifier }) => Nodes.contains(node, identifier))
            .toArray(),
    globals: ({ scopeManager }: SourceCode, names: ReadonlySet<string>): readonly ESTree.Node[] => (scopeManager.globalScope?.through ?? []).filter(({ identifier }) => names.has(identifier.name)).map(({ identifier }) => identifier),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scopes };
