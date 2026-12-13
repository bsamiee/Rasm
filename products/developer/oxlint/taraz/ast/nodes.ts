import type { ESTree, SourceCode } from '@oxlint/plugins';

// --- [TYPES] ---------------------------------------------------------------------------

type Walk = { readonly matches: (held: ESTree.Node) => boolean; readonly enters?: (child: ESTree.Node) => boolean };

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRIMARY = 19;
const BINDINGS: Partial<Record<ESTree.Node['type'], number>> = {
    SequenceExpression: 1,
    ArrowFunctionExpression: 2,
    AssignmentExpression: 2,
    YieldExpression: 2,
    ConditionalExpression: 3,
    TSAsExpression: 11,
    TSSatisfiesExpression: 11,
    AwaitExpression: 16,
    TSTypeAssertion: 16,
    UnaryExpression: 16,
    UpdateExpression: 17,
    CallExpression: 18,
    ChainExpression: 18,
    ImportExpression: 18,
    MemberExpression: 18,
    NewExpression: 18,
    TaggedTemplateExpression: 18,
    TSInstantiationExpression: 18,
    TSNonNullExpression: 18,
};
const OPERATORS: Readonly<Record<ESTree.BinaryOperator | ESTree.LogicalOperator, number>> = {
    '??': 4,
    '||': 5,
    '&&': 6,
    '|': 7,
    '^': 8,
    '&': 9,
    '==': 10,
    '!=': 10,
    '===': 10,
    '!==': 10,
    '<': 11,
    '<=': 11,
    '>': 11,
    '>=': 11,
    in: 11,
    instanceof: 11,
    '<<': 12,
    '>>': 12,
    '>>>': 12,
    '+': 13,
    '-': 13,
    '*': 14,
    '/': 14,
    '%': 14,
    '**': 15,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const is =
    <const T extends ESTree.Node['type']>(...types: readonly T[]) =>
    (node: ESTree.Node | null | undefined): node is ESTree.Node & { readonly type: T } =>
        types.some((type) => type === node?.type);

const isBound = is('ThisExpression', 'Super');
const isPaused = is('AwaitExpression', 'YieldExpression');
const isScoped = is('ClassDeclaration', 'ClassExpression', 'FunctionDeclaration', 'FunctionExpression');
const isKeyed = is('MemberExpression', 'MethodDefinition', 'Property', 'PropertyDefinition');

const children = (sourceCode: SourceCode, node: ESTree.Node): readonly ESTree.Node[] =>
    (sourceCode.visitorKeys[node.type] ?? []).flatMap((key): unknown => Object.getOwnPropertyDescriptor(node, key)?.value).filter((value): value is ESTree.Node => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string');

// --- [COMPOSITION] ---------------------------------------------------------------------

const Nodes = {
    is,
    isCallable: is('ArrowFunctionExpression', 'FunctionDeclaration', 'FunctionExpression'),
    isClass: is('ClassDeclaration', 'ClassExpression'),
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
    isUndefined: (node: ESTree.Node | null | undefined): boolean => node?.type === 'Identifier' && node.name === 'undefined',
    isParenthesized: (sourceCode: SourceCode, node: ESTree.Node): boolean => {
        const { parent } = node;
        const isEnclosed =
            ((parent?.type === 'CallExpression' || parent?.type === 'NewExpression') && parent.arguments.length === 1 && parent.arguments[0] === node) ||
            ((parent?.type === 'IfStatement' || parent?.type === 'WhileStatement' || parent?.type === 'DoWhileStatement') && parent.test === node) ||
            (parent?.type === 'SwitchStatement' && parent.discriminant === node) ||
            (parent?.type === 'ImportExpression' && parent.source === node);
        const skip = isEnclosed ? 1 : 0;
        const before = sourceCode.getTokenBefore(node, { skip });
        const after = sourceCode.getTokenAfter(node, { skip });
        return before?.type === 'Punctuator' && before.value === '(' && after?.type === 'Punctuator' && after.value === ')';
    },
    isSuspended: (sourceCode: SourceCode, node: ESTree.Node): boolean => (!isScoped(node) && Nodes.has(sourceCode, node, { matches: isBound, enters: (child) => !isScoped(child) })) || (!Nodes.isCallable(node) && Nodes.has(sourceCode, node, { matches: isPaused, enters: (child) => !Nodes.isCallable(child) })),
    precedence: (node: Pick<ESTree.BinaryExpression | ESTree.LogicalExpression, 'operator' | 'type'> | { readonly type: Exclude<ESTree.Node['type'], 'BinaryExpression' | 'LogicalExpression'> }): number =>
        node.type === 'BinaryExpression' || node.type === 'LogicalExpression' ? OPERATORS[node.operator] : (BINDINGS[node.type] ?? PRIMARY),
    equal: (sourceCode: SourceCode, left: ESTree.Node, right: ESTree.Node): boolean => {
        const ours = sourceCode.getTokens(left);
        const theirs = sourceCode.getTokens(right);
        return ours.length === theirs.length && ours.every(({ type, value }, position) => theirs[position]?.type === type && theirs[position].value === value);
    },
    contains: (outer: ESTree.Node, inner: ESTree.Node): boolean => outer.range[0] <= inner.range[0] && inner.range[1] <= outer.range[1],
    closest: <A extends ESTree.Node>(node: ESTree.Node, matches: (ancestor: ESTree.Node) => ancestor is A): A | undefined => {
        const { parent } = node;
        return parent === null || matches(parent) ? (parent ?? undefined) : Nodes.closest(parent, matches);
    },
    unwrap: (node: ESTree.Node): ESTree.Node => (node.type === 'TSAsExpression' || node.type === 'TSSatisfiesExpression' || node.type === 'TSNonNullExpression' ? Nodes.unwrap(node.expression) : node),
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
        return property?.type === 'Property' ? property.value : undefined;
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
