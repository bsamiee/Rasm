import type { ESTree, Ranged } from '@oxlint/plugins';

// --- [VALUES] --------------------------------------------------------------------------

const COMPARISONS = new Set(['===', '!==', '==', '!=', '<', '>', '<=', '>=', 'in', 'instanceof']);

// --- [TYPES] ---------------------------------------------------------------------------

type Site = ESTree.Node | null | undefined;
type Kind = ESTree.Node['type'];
type Of<T extends Kind> = ESTree.Node & { readonly type: T };
type Callable = ESTree.Function | ESTree.ArrowFunctionExpression;

// --- [OPERATIONS] ----------------------------------------------------------------------

const is =
    <const T extends Kind>(...types: readonly T[]) =>
    (node: Site): node is Of<T> =>
        types.some((type) => type === node?.type);

const isWrapper = is('TSAsExpression', 'TSNonNullExpression', 'TSSatisfiesExpression');

const Nodes = {
    // --- [KINDS]

    is,
    as: <const T extends Kind>(node: Site, ...types: readonly T[]): Of<T> | undefined => (is(...types)(node) ? node : undefined),
    acyclic: <A>(closed: A, read: (node: ESTree.Node, again: (node: Site) => A) => A): ((node: Site) => A) => {
        const enter =
            (seen: ReadonlySet<ESTree.Node>) =>
            (node: Site): A =>
                node === null || node === undefined || seen.has(node) ? closed : read(node, (next) => enter(new Set([...seen, node]))(next));
        return enter(new Set());
    },
    match: <R>(node: Site, cases: { readonly [K in Kind]?: { read(node: Of<K>): R }['read'] }): R | undefined => {
        const handlers: Partial<Record<string, { read(node: ESTree.Node): R }['read']>> = cases;
        return node === null || node === undefined ? undefined : handlers[node.type]?.(node);
    },
    isNode: (value: unknown): value is ESTree.Node => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string',
    isCallable: is('ArrowFunctionExpression', 'FunctionDeclaration', 'FunctionExpression'),
    isClass: is('ClassDeclaration', 'ClassExpression'),
    isScoped: is('ClassDeclaration', 'ClassExpression', 'FunctionDeclaration', 'FunctionExpression'),
    isOwn: (node: ESTree.Node): boolean => !Nodes.isCallable(node) && !Nodes.isClass(node),
    isLiteral: (node: Site, value: string | number | boolean): boolean => node?.type === 'Literal' && node.value === value,
    isBoolean: (node: ESTree.Node): boolean =>
        (node.type === 'BinaryExpression' && COMPARISONS.has(node.operator)) || (node.type === 'UnaryExpression' && node.operator === '!') || (node.type === 'Literal' && typeof node.value === 'boolean') || (node.type === 'LogicalExpression' && Nodes.isBoolean(node.left) && Nodes.isBoolean(node.right)),

    // --- [POSITION]

    contains: (outer: Ranged, inner: Ranged): boolean => outer.range[0] <= inner.range[0] && inner.range[1] <= outer.range[1],
    closest: <A extends ESTree.Node>(node: ESTree.Node, matches: (ancestor: ESTree.Node) => ancestor is A): A | undefined => {
        const { parent } = node;
        return parent === null || matches(parent) ? (parent ?? undefined) : Nodes.closest(parent, matches);
    },
    enclosing: (node: ESTree.Node, matches: (call: ESTree.CallExpression) => boolean): ESTree.CallExpression | undefined => Nodes.closest(node, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && matches(ancestor)),
    owner: <const T extends Kind>(node: Site, type: T, slot: keyof Of<T>): Of<T> | undefined => {
        const parent = Nodes.as(node?.parent, type);
        const held: unknown = parent?.[slot];
        return held === node || (Array.isArray(held) && held.includes(node)) ? parent : undefined;
    },
    call: (callee: Site): ESTree.CallExpression | undefined => Nodes.owner(callee, 'CallExpression', 'callee'),
    argument: (node: Site, at: number): ESTree.CallExpression | undefined => {
        const call = Nodes.as(node?.parent, 'CallExpression');
        return call?.arguments.at(at) === node ? call : undefined;
    },
    access: (object: Site) => {
        const member = Nodes.owner(object, 'MemberExpression', 'object');
        return { member, name: Nodes.key(member) ?? '', call: Nodes.call(member) };
    },
    isUnder: (node: ESTree.Node, directives: readonly unknown[]): boolean => {
        const owner = Nodes.closest(node, Nodes.isCallable);
        return owner !== undefined && (Nodes.as(owner.body, 'BlockStatement')?.body.some((statement) => 'directive' in statement && directives.includes(statement.directive)) === true || Nodes.isUnder(owner, directives));
    },

    // --- [PARTS]

    unwrap: (node: ESTree.Node): ESTree.Node => (isWrapper(node) ? Nodes.unwrap(node.expression) : node),
    outer: (node: ESTree.Node): ESTree.Node => (isWrapper(node.parent) && node.parent.expression === node ? Nodes.outer(node.parent) : node),
    head: (node: Site): ESTree.Node | undefined => (node?.type === 'CallExpression' ? Nodes.head(node.callee) : (node ?? undefined)),
    receiver: (call: Site, method: string): ESTree.Node | undefined => {
        const callee = Nodes.as(Nodes.as(call, 'CallExpression')?.callee, 'MemberExpression');
        return Nodes.key(callee) === method ? callee?.object : undefined;
    },
    choices: (node: Site): readonly ESTree.Node[] => {
        const held = node === null || node === undefined ? undefined : Nodes.unwrap(node);
        return held?.type === 'ConditionalExpression' ? [held.consequent, held.alternate].flatMap(Nodes.choices) : [held ?? []].flat();
    },
    literal: (node: Site): ESTree.Node | undefined => (node?.type === 'TSAsExpression' && Nodes.isConst(node.typeAnnotation) ? node.expression : (node ?? undefined)),
    sole: <A>(items: readonly A[] | undefined): A | undefined => (items?.length === 1 ? items[0] : undefined),
    statements: (body: Site): readonly ESTree.Node[] => (body?.type === 'BlockStatement' ? body.body : [body ?? []].flat()),
    constant: (node: Site): ESTree.VariableDeclarator | undefined => (node?.type === 'VariableDeclarator' && node.parent.type === 'VariableDeclaration' && node.parent.kind === 'const' ? node : undefined),
    returned: (node: Site): ESTree.Node | undefined => {
        const body = Nodes.isCallable(node) ? node.body : undefined;
        return (body?.type === 'BlockStatement' ? Nodes.as(Nodes.sole(body.body), 'ReturnStatement')?.argument : body) ?? undefined;
    },
    property: (node: Site, name: string): ESTree.Node | undefined => {
        const property = Nodes.as(node, 'ObjectExpression')?.properties.find((held) => Nodes.key(held) === name);
        return property?.type === 'Property' && property.kind === 'init' && !property.method ? property.value : undefined;
    },

    // --- [NAMES]

    key: (node: Site): string | undefined => {
        const keyed = Nodes.as(node, 'MemberExpression', 'MethodDefinition', 'Property', 'PropertyDefinition');
        const held = keyed?.type === 'MemberExpression' ? keyed.property : keyed?.key;
        const named = held?.type === 'Identifier' && keyed?.computed === false ? held.name : undefined;
        const label = held?.type === 'Literal' ? `${held.value}` : named;
        return node?.type === 'TSQualifiedName' ? node.right.name : label;
    },
    name: (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name),
    isPrototype: (node: ESTree.Node): boolean => node.type === 'Property' && node.kind === 'init' && !node.computed && !node.shorthand && !node.method && Nodes.key(node) === '__proto__',
    isPublic: (node: ESTree.Node): boolean => (!('accessibility' in node) || (node.accessibility !== 'private' && node.accessibility !== 'protected')) && (!('key' in node) || node.key.type !== 'PrivateIdentifier'),

    // --- [TYPES]

    typeName: (type: Site): ESTree.TSTypeName | undefined => Nodes.as(type, 'TSTypeReference')?.typeName,
    isConst: (type: ESTree.TSType): boolean => Nodes.as(Nodes.typeName(type), 'Identifier')?.name === 'const',
    mutable: (type: ESTree.TSType | null | undefined): ESTree.TSType | null | undefined => (type?.type === 'TSTypeOperator' && type.operator === 'readonly' ? type.typeAnnotation : type),
    annotation: (node: Site): ESTree.TSType | undefined => (node !== null && node !== undefined && 'typeAnnotation' in node && node.typeAnnotation?.type === 'TSTypeAnnotation' ? node.typeAnnotation.typeAnnotation : undefined),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Callable, Nodes, type Site };
