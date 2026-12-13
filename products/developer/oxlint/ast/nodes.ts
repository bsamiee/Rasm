import type { ESTree, SourceCode } from '@oxlint/plugins';

// --- [OPERATIONS] ----------------------------------------------------------------------

const children = (sourceCode: SourceCode, node: ESTree.Node): readonly ESTree.Node[] =>
    (sourceCode.visitorKeys[node.type] ?? [])
        .flatMap((key): readonly unknown[] => {
            const value: unknown = Object.getOwnPropertyDescriptor(node, key)?.value;
            return Array.isArray(value) ? value : [value];
        })
        .filter((value): value is ESTree.Node => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string');

// --- [COMPOSITION] ---------------------------------------------------------------------

const Nodes = {
    isCallable: (node: ESTree.Node | null | undefined): node is ESTree.Function | ESTree.ArrowFunctionExpression => node?.type === 'ArrowFunctionExpression' || node?.type === 'FunctionExpression' || node?.type === 'FunctionDeclaration',
    isClass: (node: ESTree.Node | null | undefined): node is ESTree.Class => node?.type === 'ClassDeclaration' || node?.type === 'ClassExpression',
    isLiteral: (node: ESTree.Node | null | undefined, value: string | number | boolean): boolean => node?.type === 'Literal' && node.value === value,
    isUndefined: (node: ESTree.Node | null | undefined): boolean => node?.type === 'Identifier' && node.name === 'undefined',
    contains: (outer: ESTree.Node, inner: ESTree.Node): boolean => outer.range[0] <= inner.range[0] && inner.range[1] <= outer.range[1],
    closest: <A extends ESTree.Node>(node: ESTree.Node, matches: (ancestor: ESTree.Node) => ancestor is A): A | undefined => {
        const { parent } = node;
        const hit = parent !== null && matches(parent) ? parent : undefined;
        const recurse = parent !== null && hit === undefined ? Nodes.closest(parent, matches) : undefined;
        return hit ?? recurse;
    },
    unwrap: (node: ESTree.Node): ESTree.Node => (node.type === 'TSAsExpression' || node.type === 'TSSatisfiesExpression' || node.type === 'TSNonNullExpression' ? Nodes.unwrap(node.expression) : node),
    key: (node: ESTree.Node | null | undefined): string | undefined => {
        const qualified = node?.type === 'TSQualifiedName' ? node.right.name : undefined;
        const ownerKey = node?.type === 'Property' || node?.type === 'PropertyDefinition' || node?.type === 'MethodDefinition' ? node.key : undefined;
        const propNode = node?.type === 'MemberExpression' ? node.property : ownerKey;
        const computed = node?.type === 'MemberExpression' || node?.type === 'Property' || node?.type === 'PropertyDefinition' || node?.type === 'MethodDefinition' ? node.computed : true;
        const identName = propNode?.type === 'Identifier' && !computed ? propNode.name : undefined;
        const memberKey = propNode?.type === 'Literal' ? `${propNode.value}` : identName;
        return qualified ?? memberKey;
    },
    property: (node: ESTree.Node | null | undefined, name: string): ESTree.Node | undefined => {
        const property = node?.type === 'ObjectExpression' ? node.properties.find((held) => Nodes.key(held) === name) : undefined;
        return property?.type === 'Property' ? property.value : undefined;
    },
    returned: (node: ESTree.Node | null | undefined): ESTree.Node | undefined => {
        const body = Nodes.isCallable(node) ? (node.body ?? undefined) : undefined;
        const only = body?.type === 'BlockStatement' && body.body.length === 1 ? body.body[0] : undefined;
        const blockReturn = only?.type === 'ReturnStatement' ? (only.argument ?? undefined) : undefined;
        return body?.type === 'BlockStatement' ? blockReturn : body;
    },
    has: (sourceCode: SourceCode, node: ESTree.Node, { matches, enters = () => true }: { readonly matches: (held: ESTree.Node) => boolean; readonly enters?: (child: ESTree.Node) => boolean }): boolean =>
        matches(node) || children(sourceCode, node).some((child) => enters(child) && Nodes.has(sourceCode, child, { matches, enters })),
    all: (sourceCode: SourceCode, node: ESTree.Node, { matches, enters = () => true }: { readonly matches: (held: ESTree.Node) => boolean; readonly enters?: (child: ESTree.Node) => boolean }): readonly ESTree.Node[] => [
        ...[node].filter(matches),
        ...children(sourceCode, node)
            .filter(enters)
            .flatMap((child) => Nodes.all(sourceCode, child, { matches, enters })),
    ],
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Nodes };
