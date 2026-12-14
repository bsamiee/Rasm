import type { ESTree, Ranged, SourceCode } from '@oxlint/plugins';

// --- [TYPES] ---------------------------------------------------------------------------

type Walk = { readonly matches: (held: ESTree.Node) => boolean; readonly enters?: (child: ESTree.Node) => boolean };

// --- [OPERATIONS] ----------------------------------------------------------------------

const is =
    <const T extends ESTree.Node['type']>(...types: readonly T[]) =>
    (node: ESTree.Node | null | undefined): node is ESTree.Node & { readonly type: T } =>
        types.some((type) => type === node?.type);

const isWrapper = is('TSAsExpression', 'TSNonNullExpression', 'TSSatisfiesExpression');
const isBound = is('ThisExpression', 'Super');
const isPaused = is('AwaitExpression', 'YieldExpression');
const isScoped = is('ClassDeclaration', 'ClassExpression', 'FunctionDeclaration', 'FunctionExpression');
const isKeyed = is('MemberExpression', 'MethodDefinition', 'Property', 'PropertyDefinition');
const equality = new Set(['===', '!==', '==', '!=']);
const isConstant = (node: ESTree.Node): boolean => (node.type === 'Literal' && !('regex' in node)) || (node.type === 'TemplateLiteral' && node.expressions.length === 0);

const isNode = (value: unknown): value is ESTree.Node => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string';
const children = (sourceCode: SourceCode, node: ESTree.Node): readonly ESTree.Node[] => (sourceCode.visitorKeys[node.type] ?? []).flatMap((key): unknown => Reflect.get(node, key)).filter(isNode);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Nodes = {
    is,
    isNode,
    isCallable: is('ArrowFunctionExpression', 'FunctionDeclaration', 'FunctionExpression'),
    isClass: is('ClassDeclaration', 'ClassExpression'),
    isOwn: (node: ESTree.Node): boolean => !Nodes.isCallable(node) && !Nodes.isClass(node),
    isMainGuard: (node: ESTree.Node): boolean =>
        node.type === 'IfStatement' &&
        node.parent.type === 'Program' &&
        node.alternate === null &&
        node.test.type === 'MemberExpression' &&
        !node.test.computed &&
        node.test.property.type === 'Identifier' &&
        node.test.property.name === 'main' &&
        node.test.object.type === 'MetaProperty' &&
        node.test.object.meta.name === 'import' &&
        node.test.object.property.name === 'meta',
    isLiteral: (node: ESTree.Node | null | undefined, value: string | number | boolean): boolean => node?.type === 'Literal' && node.value === value,
    compared: (node: ESTree.Node): ESTree.Node | undefined => (node.type === 'BinaryExpression' && equality.has(node.operator) ? ((isConstant(node.left) ? node.right : undefined) ?? (isConstant(node.right) ? node.left : undefined)) : undefined),
    tagSubject: (node: ESTree.Node): ESTree.Expression | undefined => {
        const member = node.type === 'SwitchStatement' ? node.discriminant : Nodes.compared(node);
        return member?.type === 'MemberExpression' && Nodes.key(member) === '_tag' ? member.object : undefined;
    },
    isConst: (type: ESTree.TSType): boolean => type.type === 'TSTypeReference' && type.typeName.type === 'Identifier' && type.typeName.name === 'const',
    mutable: (type: ESTree.TSType | null | undefined): ESTree.TSType | null | undefined => (type?.type === 'TSTypeOperator' && type.operator === 'readonly' ? type.typeAnnotation : type),
    annotation: (node: ESTree.Node | null | undefined): ESTree.TSType | undefined => (node !== null && node !== undefined && 'typeAnnotation' in node && node.typeAnnotation?.type === 'TSTypeAnnotation' ? node.typeAnnotation.typeAnnotation : undefined),
    isSuspended: (sourceCode: SourceCode, node: ESTree.Node): boolean => (!isScoped(node) && Nodes.has(sourceCode, node, { matches: isBound, enters: (child) => !isScoped(child) })) || (!Nodes.isCallable(node) && Nodes.has(sourceCode, node, { matches: isPaused, enters: (child) => !Nodes.isCallable(child) })),
    equal: (sourceCode: SourceCode, left: ESTree.Node, right: ESTree.Node): boolean => {
        const ours = sourceCode.getTokens(left);
        const theirs = sourceCode.getTokens(right);
        return ours.length === theirs.length && ours.every(({ type, value }, position) => theirs[position]?.type === type && theirs[position].value === value);
    },
    contains: (outer: Ranged, inner: Ranged): boolean => outer.range[0] <= inner.range[0] && inner.range[1] <= outer.range[1],
    closest: <A extends ESTree.Node>(node: ESTree.Node, matches: (ancestor: ESTree.Node) => ancestor is A): A | undefined => {
        const { parent } = node;
        return parent === null || matches(parent) ? (parent ?? undefined) : Nodes.closest(parent, matches);
    },
    unwrap: (node: ESTree.Node): ESTree.Node => (isWrapper(node) ? Nodes.unwrap(node.expression) : node),
    outer: (node: ESTree.Node): ESTree.Node => (isWrapper(node.parent) && node.parent.expression === node ? Nodes.outer(node.parent) : node),
    constant: (node: ESTree.Node | null | undefined): ESTree.VariableDeclarator | undefined => (node?.type === 'VariableDeclarator' && node.parent.type === 'VariableDeclaration' && node.parent.kind === 'const' ? node : undefined),
    head: (node: ESTree.Node | null | undefined): ESTree.Node | undefined => (node?.type === 'CallExpression' ? Nodes.head(node.callee) : (node ?? undefined)),
    call: (callee: ESTree.Node | null | undefined): ESTree.CallExpression | undefined => {
        const parent = callee?.parent;
        return parent?.type === 'CallExpression' && parent.callee === callee ? parent : undefined;
    },
    key: (node: ESTree.Node | null | undefined): string | undefined => {
        const keyed = isKeyed(node) ? node : undefined;
        const held = keyed?.type === 'MemberExpression' ? keyed.property : keyed?.key;
        const named = held?.type === 'Identifier' && keyed?.computed === false ? held.name : undefined;
        const label = held?.type === 'Literal' ? `${held.value}` : named;
        return node?.type === 'TSQualifiedName' ? node.right.name : label;
    },
    property: (node: ESTree.Node | null | undefined, name: string): ESTree.Node | undefined => {
        const property = node?.type === 'ObjectExpression' ? node.properties.find((held) => Nodes.key(held) === name) : undefined;
        return property?.type === 'Property' && property.kind === 'init' && !property.method ? property.value : undefined;
    },
    returned: (node: ESTree.Node | null | undefined): ESTree.Node | undefined => {
        const body = Nodes.isCallable(node) ? (node.body ?? undefined) : undefined;
        const only = body?.type === 'BlockStatement' && body.body.length === 1 ? body.body[0] : undefined;
        const blockReturn = only?.type === 'ReturnStatement' ? (only.argument ?? undefined) : undefined;
        return body?.type === 'BlockStatement' ? blockReturn : body;
    },
    has: (sourceCode: SourceCode, node: ESTree.Node, { matches, enters = () => true }: Walk): boolean => matches(node) || children(sourceCode, node).some((child) => enters(child) && Nodes.has(sourceCode, child, { matches, enters })),
    all: (sourceCode: SourceCode, node: ESTree.Node, { matches, enters = () => true }: Walk): readonly ESTree.Node[] => [
        ...[node].filter(matches),
        ...children(sourceCode, node)
            .filter(enters)
            .flatMap((child) => Nodes.all(sourceCode, child, { matches, enters })),
    ],
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Nodes };
