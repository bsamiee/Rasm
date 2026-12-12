import type { Definition, ESTree, Reference, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const indexes = new WeakMap<ESTree.Program, ReadonlyMap<ESTree.Node, Reference>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const index = ({ ast, scopeManager }: SourceCode): ReadonlyMap<ESTree.Node, Reference> => indexes.getOrInsertComputed(ast, () => new Map(scopeManager.scopes.flatMap(({ references }) => references.map((reference) => [reference.identifier, reference]))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Scopes = {
    binds: (scope: Scope | null, name: string): boolean => scope !== null && ((scope.set.get(name)?.defs.length ?? 0) > 0 || Scopes.binds(scope.upper, name)),
    resolve: (sourceCode: SourceCode, node: ESTree.Node): Variable | undefined => index(sourceCode).get(node)?.resolved ?? undefined,
    declared: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Variable | undefined => (node?.type === 'Identifier' ? sourceCode.getScope(node).set.get(node.name) : undefined),
    reads: (variable: Variable | undefined): readonly ESTree.Node[] => (variable?.references ?? []).filter(({ init }) => !init).map(({ identifier }) => identifier),
    definition: (variable: Variable | undefined): Definition | undefined => variable?.defs.find(({ node }) => node.type !== 'TSTypeAliasDeclaration' && node.type !== 'TSInterfaceDeclaration') ?? variable?.defs[0],
    isModuleLevel: ({ scope }: Variable): boolean => scope.type === 'module' || scope.type === 'global',
    references: (sourceCode: SourceCode, node: ESTree.Node): readonly Reference[] =>
        index(sourceCode)
            .values()
            .filter(({ identifier }) => Nodes.contains(node, identifier))
            .toArray(),
    globals: ({ scopeManager }: SourceCode, names: ReadonlySet<string>): readonly ESTree.Node[] => (scopeManager.globalScope?.through ?? []).filter(({ identifier }) => names.has(identifier.name)).map(({ identifier }) => identifier),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scopes };
