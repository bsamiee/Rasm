import type { ESTree, SourceCode } from '@oxlint/plugins';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAstNode = (value: unknown): value is ESTree.Node => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Nodes = {
    isCallable: (node: ESTree.Node | null | undefined): node is ESTree.Function | ESTree.ArrowFunctionExpression => node?.type === 'ArrowFunctionExpression' || node?.type === 'FunctionExpression' || node?.type === 'FunctionDeclaration',
    isClass: (node: ESTree.Node | null | undefined): node is ESTree.Class => node?.type === 'ClassDeclaration' || node?.type === 'ClassExpression',
    isLiteral: (node: ESTree.Node | null | undefined, value: string | number | boolean): boolean => node?.type === 'Literal' && node.value === value,
    isUndefined: (node: ESTree.Node | null | undefined): boolean => node?.type === 'Identifier' && node.name === 'undefined',
    contains: (outer: ESTree.Node, inner: ESTree.Node): boolean => outer.range[0] <= inner.range[0] && inner.range[1] <= outer.range[1],
    closest: <A extends ESTree.Node>(node: ESTree.Node, matches: (ancestor: ESTree.Node) => ancestor is A): A | undefined => {
        const { parent } = node;
        if (parent === null) {
            return undefined;
        }
        return matches(parent) ? parent : Nodes.closest(parent, matches);
    },
    unwrap: (node: ESTree.Node): ESTree.Node => (node.type === 'TSAsExpression' || node.type === 'TSSatisfiesExpression' || node.type === 'TSNonNullExpression' ? Nodes.unwrap(node.expression) : node),
    key: (node: ESTree.Node | null | undefined): string | undefined => {
        if (node?.type === 'TSQualifiedName') {
            return node.right.name;
        }
        if (node?.type !== 'MemberExpression' && node?.type !== 'Property' && node?.type !== 'PropertyDefinition') {
            return undefined;
        }
        const key = node.type === 'MemberExpression' ? node.property : node.key;
        if (key.type === 'Literal') {
            return `${key.value}`;
        }
        return key.type === 'Identifier' && !node.computed ? key.name : undefined;
    },
    property: (node: ESTree.Node | null | undefined, name: string): ESTree.Node | undefined => {
        const property = node?.type === 'ObjectExpression' ? node.properties.find((held) => Nodes.key(held) === name) : undefined;
        return property?.type === 'Property' ? property.value : undefined;
    },
    returned: (node: ESTree.Node | null | undefined): ESTree.Node | undefined => {
        if (!Nodes.isCallable(node) || node.body?.type !== 'BlockStatement') {
            return Nodes.isCallable(node) ? (node.body ?? undefined) : undefined;
        }
        const [statement, ...rest] = node.body.body;
        return rest.length === 0 && statement?.type === 'ReturnStatement' ? (statement.argument ?? undefined) : undefined;
    },
    hasType: (sourceCode: SourceCode, node: ESTree.Node, target: ESTree.Node['type']): boolean =>
        node.type === target ||
        (sourceCode.visitorKeys[node.type] ?? []).some((key) => {
            const value: unknown = Object.getOwnPropertyDescriptor(node, key)?.value;
            return Array.isArray(value) ? value.some((item) => isAstNode(item) && Nodes.hasType(sourceCode, item, target)) : isAstNode(value) && Nodes.hasType(sourceCode, value, target);
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Nodes };
