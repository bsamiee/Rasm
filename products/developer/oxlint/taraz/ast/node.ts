import type { ESTree, Ranged } from '@oxlint/plugins';

// --- [VALUES] --------------------------------------------------------------------------

const COMPARISONS = new Set(['===', '!==', '==', '!=', '<', '>', '<=', '>=', 'in', 'instanceof']);

// --- [TYPES] ---------------------------------------------------------------------------

type Node = ESTree.Node | null | undefined;
type Kind = ESTree.Node['type'];
type Of<T extends Kind> = ESTree.Node & { readonly type: T };

// --- [OPERATIONS] ----------------------------------------------------------------------

const is =
    <const T extends Kind>(...types: readonly T[]) =>
    (node: Node): node is Of<T> =>
        types.some((type) => type === node?.type);

const Node = {
    // --- [KINDS]

    is,
    as: <const T extends Kind>(node: Node, ...types: readonly T[]): Of<T> | undefined => (is(...types)(node) ? node : undefined),
    acyclic: <A>(empty: A, read: (node: ESTree.Node, again: (node: Node) => A) => A): ((node: Node) => A) => {
        const enter =
            (visited: ReadonlySet<ESTree.Node>) =>
            (node: Node): A =>
                node === null || node === undefined || visited.has(node) ? empty : read(node, (next) => enter(new Set([...visited, node]))(next));
        return enter(new Set());
    },
    match: <R>(node: Node, cases: { readonly [K in Kind]?: { read(node: Of<K>): R }['read'] }): R | undefined => {
        const handlers: Partial<Record<string, { read(node: ESTree.Node): R }['read']>> = cases;
        return node === null || node === undefined ? undefined : handlers[node.type]?.(node);
    },
    isNode: (value: unknown): value is ESTree.Node => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string',
    isCallable: is('ArrowFunctionExpression', 'FunctionDeclaration', 'FunctionExpression'),
    isClass: is('ClassDeclaration', 'ClassExpression'),
    isScoped: is('ClassDeclaration', 'ClassExpression', 'FunctionDeclaration', 'FunctionExpression'),
    isWrapper: is('TSAsExpression', 'TSNonNullExpression', 'TSSatisfiesExpression'),
    isOwn: (node: ESTree.Node): boolean => !Node.isCallable(node) && !Node.isClass(node),
    isLiteral: (node: Node, value: string | number | boolean): boolean => node?.type === 'Literal' && node.value === value,
    isComparison: (node: ESTree.Node): boolean => node.type === 'BinaryExpression' && COMPARISONS.has(node.operator),
    returnsValue: (node: ESTree.Node): boolean => node.type === 'ReturnStatement' && node.argument !== null,
    isBoolean: (node: ESTree.Node): boolean => Node.isComparison(node) || (node.type === 'UnaryExpression' && node.operator === '!') || (node.type === 'Literal' && typeof node.value === 'boolean') || (node.type === 'LogicalExpression' && Node.isBoolean(node.left) && Node.isBoolean(node.right)),

    // --- [POSITION]

    contains: (outer: Ranged, inner: Ranged): boolean => outer.range[0] <= inner.range[0] && inner.range[1] <= outer.range[1],
    closest: <A extends ESTree.Node>(node: ESTree.Node, matches: (ancestor: ESTree.Node) => ancestor is A): A | undefined => {
        const { parent } = node;
        return parent === null || matches(parent) ? (parent ?? undefined) : Node.closest(parent, matches);
    },
    enclosing: (node: ESTree.Node, matches: (call: ESTree.CallExpression) => boolean): ESTree.CallExpression | undefined => Node.closest(node, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && matches(ancestor)),
    owner: <const T extends Kind>(node: Node, type: T, slot: keyof Of<T>): Of<T> | undefined => {
        const parent = Node.as(node?.parent, type);
        const slotValue: unknown = parent?.[slot];
        return slotValue === node || (Array.isArray(slotValue) && slotValue.includes(node)) ? parent : undefined;
    },
    call: (callee: Node): ESTree.CallExpression | undefined => Node.owner(callee, 'CallExpression', 'callee'),
    invocation: (callee: Node): ESTree.CallExpression | ESTree.NewExpression | undefined => Node.call(callee) ?? Node.owner(callee, 'NewExpression', 'callee'),
    argument: (node: Node, index: number): ESTree.CallExpression | undefined => {
        const call = Node.as(node?.parent, 'CallExpression');
        return call?.arguments.at(index) === node ? call : undefined;
    },
    access: (object: Node) => {
        const member = Node.owner(object, 'MemberExpression', 'object');
        return { member, name: Node.key(member) ?? '', call: Node.call(member) };
    },
    isUnder: (node: ESTree.Node, directives: readonly unknown[]): boolean => {
        const owner = Node.closest(node, Node.isCallable);
        return owner !== undefined && (Node.as(owner.body, 'BlockStatement')?.body.some((statement) => 'directive' in statement && directives.includes(statement.directive)) === true || Node.isUnder(owner, directives));
    },

    // --- [PARTS]

    unwrap: (node: ESTree.Node): ESTree.Node => (Node.isWrapper(node) ? Node.unwrap(node.expression) : node),
    outer: (node: ESTree.Node): ESTree.Node => (Node.isWrapper(node.parent) && node.parent.expression === node ? Node.outer(node.parent) : node),
    head: (node: Node): ESTree.Node | undefined => (node?.type === 'CallExpression' ? Node.head(node.callee) : (node ?? undefined)),
    receiver: (call: Node, method: string): ESTree.Node | undefined => {
        const callee = Node.as(Node.as(call, 'CallExpression')?.callee, 'MemberExpression');
        return Node.key(callee) === method ? callee?.object : undefined;
    },
    choices: (node: Node): readonly ESTree.Node[] => {
        const value = node === null || node === undefined ? undefined : Node.unwrap(node);
        return value?.type === 'ConditionalExpression' ? [value.consequent, value.alternate].flatMap(Node.choices) : [value ?? []].flat();
    },
    literal: (node: Node): ESTree.Node | undefined => (node?.type === 'TSAsExpression' && Node.isConst(node.typeAnnotation) ? node.expression : (node ?? undefined)),
    sole: <A>(items: readonly A[] | undefined): A | undefined => (items?.length === 1 ? items[0] : undefined),
    statements: (body: Node): readonly ESTree.Node[] => (body?.type === 'BlockStatement' ? body.body : [body ?? []].flat()),
    constant: (node: Node): ESTree.VariableDeclarator | undefined => (node?.type === 'VariableDeclarator' && node.parent.type === 'VariableDeclaration' && node.parent.kind === 'const' ? node : undefined),
    returnValue: (node: Node): ESTree.Node | undefined => {
        const body = Node.isCallable(node) ? node.body : undefined;
        return (body?.type === 'BlockStatement' ? Node.as(Node.sole(body.body), 'ReturnStatement')?.argument : body) ?? undefined;
    },
    property: (node: Node, name: string): ESTree.Node | undefined => {
        const property = Node.as(node, 'ObjectExpression')?.properties.find((field) => Node.key(field) === name);
        return property?.type === 'Property' && property.kind === 'init' && !property.method ? property.value : undefined;
    },

    // --- [NAMES]

    key: (node: Node): string | undefined => {
        const owner = Node.as(node, 'MemberExpression', 'MethodDefinition', 'Property', 'PropertyDefinition');
        const key = owner?.type === 'MemberExpression' ? owner.property : owner?.key;
        const name = key?.type === 'Identifier' && owner?.computed === false ? key.name : undefined;
        const label = key?.type === 'Literal' ? `${key.value}` : name;
        return node?.type === 'TSQualifiedName' ? node.right.name : label;
    },
    name: (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name),
    isPrototype: (node: ESTree.Node): boolean => node.type === 'Property' && node.kind === 'init' && !node.computed && !node.shorthand && !node.method && Node.key(node) === '__proto__',
    isPublic: (node: ESTree.Node): boolean => (!('accessibility' in node) || (node.accessibility !== 'private' && node.accessibility !== 'protected')) && (!('key' in node) || node.key.type !== 'PrivateIdentifier'),

    // --- [TYPES]

    typeName: (type: Node): ESTree.TSTypeName | undefined => Node.as(type, 'TSTypeReference')?.typeName,
    isConst: (type: ESTree.TSType): boolean => Node.as(Node.typeName(type), 'Identifier')?.name === 'const',
    withoutReadonly: (type: ESTree.TSType | null | undefined): ESTree.TSType | null | undefined => (type?.type === 'TSTypeOperator' && type.operator === 'readonly' ? type.typeAnnotation : type),
    annotation: (node: Node): ESTree.TSType | undefined => (node !== null && node !== undefined && 'typeAnnotation' in node && node.typeAnnotation?.type === 'TSTypeAnnotation' ? node.typeAnnotation.typeAnnotation : undefined),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Node };
