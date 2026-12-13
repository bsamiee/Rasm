import type { Definition, ESTree, Reference, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Static = { readonly value: string | number | boolean | null | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLOBALS = new Map<string, Static>([
    ['undefined', { value: undefined }],
    ['Infinity', { value: Number.POSITIVE_INFINITY }],
]);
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
        const init = Scopes.initializer(sourceCode, node);
        const global = node.type === 'Identifier' && Scopes.isGlobal(sourceCode, node, node.name) ? GLOBALS.get(node.name) : undefined;
        return init === undefined ? global : evaluate(sourceCode, init, seen);
    },
    MemberExpression: (sourceCode, node) => (node.type === 'MemberExpression' && Nodes.key(node) === 'POSITIVE_INFINITY' && Scopes.isGlobal(sourceCode, node.object, 'Number') ? { value: Number.POSITIVE_INFINITY } : undefined),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Scopes = {
    lookup: (scope: Scope | null, name: string): Variable | undefined => (scope === null ? undefined : (scope.set.get(name) ?? Scopes.lookup(scope.upper, name))),
    binds: (scope: Scope | null, name: string): boolean => (Scopes.lookup(scope, name)?.defs.length ?? 0) > 0,
    resolve: (sourceCode: SourceCode, node: ESTree.Node): Variable | undefined => index(sourceCode).get(node)?.resolved ?? undefined,
    declared: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Variable | undefined => (node?.type === 'Identifier' ? sourceCode.getScope(node).set.get(node.name) : undefined),
    reads: (variable: Variable | undefined): readonly ESTree.Node[] => (variable?.references ?? []).filter(({ init }) => !init).map(({ identifier }) => identifier),
    definition: (variable: Variable | undefined): Definition | undefined => variable?.defs.find(({ node }) => node.type !== 'TSTypeAliasDeclaration' && node.type !== 'TSInterfaceDeclaration') ?? variable?.defs[0],
    initializer: (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node | undefined => {
        const held = Scopes.definition(Scopes.resolve(sourceCode, node))?.node;
        return held?.type === 'VariableDeclarator' && held.id.type === 'Identifier' && held.parent.type === 'VariableDeclaration' && held.parent.kind === 'const' ? (held.init ?? undefined) : undefined;
    },
    origin: (sourceCode: SourceCode, node: ESTree.Node | null | undefined, mode: 'value' | 'unescaped' = 'value'): ESTree.Node | undefined => {
        const read = (value: ESTree.Node, seen: ReadonlySet<ESTree.Node>): ESTree.Node | undefined => {
            const held = Nodes.unwrap(value);
            const revisited = seen.has(held);
            const shared = mode === 'unescaped' && Scopes.resolve(sourceCode, held)?.references.some(({ identifier, init }) => !init && identifier !== held) === true;
            const initializer = revisited || shared ? undefined : Scopes.initializer(sourceCode, held);
            const origin = initializer === undefined ? held : read(initializer, new Set([...seen, held]));
            return revisited ? undefined : origin;
        };
        return node === null || node === undefined ? undefined : read(node, new Set());
    },
    property: (sourceCode: SourceCode, node: ESTree.Node | null | undefined, name: string): ESTree.Node | null | undefined => {
        const read = (value: ESTree.Node | null | undefined, seen: ReadonlySet<ESTree.Node>): ESTree.Node | null | undefined => {
            const object = Scopes.origin(sourceCode, value, 'unescaped');
            return object?.type !== 'ObjectExpression' || seen.has(object)
                ? undefined
                : object.properties.reduceRight<ESTree.Node | null | undefined>((later, field) => {
                      const key = Nodes.key(field);
                      const inherited = key === '__proto__' && field.type === 'Property' && !field.computed && !field.shorthand && !field.method;
                      const supplied = key === name && field.type === 'Property' && field.kind === 'init' ? field.value : undefined;
                      const missing = key !== undefined && key !== name && !inherited;
                      const own = missing ? null : supplied;
                      const result = later === null && field.type === 'SpreadElement' ? read(field.argument, new Set([...seen, object])) : own;
                      return later === null ? result : later;
                  }, null);
        };
        return read(node, new Set());
    },
    imported: (sourceCode: SourceCode, node: ESTree.Node): { readonly source: string; readonly name: string } | undefined => {
        const definition = Scopes.definition(Scopes.resolve(sourceCode, node.type === 'MemberExpression' ? node.object : node));
        const specifier = definition?.type === 'ImportBinding' ? definition.node : undefined;
        const declaration = specifier?.parent;
        const isModule = specifier?.type === 'ImportNamespaceSpecifier' || specifier?.type === 'ImportDefaultSpecifier';
        const direct = node.type === 'Identifier' && specifier?.type === 'ImportSpecifier' && specifier.importKind !== 'type' ? specifier.imported : undefined;
        const name = (isModule && node.type === 'MemberExpression' ? Nodes.key(node) : undefined) ?? (direct?.type === 'Identifier' ? direct.name : direct?.value);
        return declaration?.type === 'ImportDeclaration' && declaration.importKind !== 'type' && name !== undefined ? { source: declaration.source.value, name } : undefined;
    },
    isGlobal: (sourceCode: SourceCode, node: ESTree.Node, name: string): boolean => {
        const global = (identifier: ESTree.Node, named: string): boolean => identifier.type === 'Identifier' && identifier.name === named && (Scopes.resolve(sourceCode, identifier)?.defs.length ?? 0) === 0;
        return global(node, name) || (node.type === 'MemberExpression' && Nodes.key(node) === name && (global(node.object, 'globalThis') || global(node.object, 'window')));
    },
    value: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Static | undefined => (node === null || node === undefined ? undefined : evaluate(sourceCode, node, new Set())),
    isModuleLevel: ({ scope }: Variable): boolean => scope.type === 'module' || scope.type === 'global',
    isClosed: (sourceCode: SourceCode, node: ESTree.Node): boolean => !Nodes.isSuspended(sourceCode, node) && Scopes.references(sourceCode, node).every(({ resolved }) => resolved === null || Scopes.isModuleLevel(resolved) || resolved.identifiers.every((identifier) => Nodes.contains(node, identifier))),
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
