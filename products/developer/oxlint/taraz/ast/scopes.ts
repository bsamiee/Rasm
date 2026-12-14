import { isBuiltin } from 'node:module';
import type { Definition, ESTree, Reference, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Static = { readonly value: string | number | bigint | boolean | null | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLOBALS = new Map<string, Static>([
    ['undefined', { value: undefined }],
    ['Infinity', { value: Number.POSITIVE_INFINITY }],
]);
const indexes = new WeakMap<ESTree.Program, ReadonlyMap<ESTree.Node, Reference>>();
const ARRAY_COPIES = new Set(['concat', 'filter', 'flat', 'flatMap', 'map', 'slice', 'toReversed', 'toSorted', 'toSpliced', 'with']);
const ARRAY_BUILDERS = new Map([
    ['copy', 1],
    ['empty', 0],
    ['filter', 2],
    ['filterMap', 2],
    ['flatMap', 2],
    ['getSomes', 1],
    ['make', 0],
    ['makeBy', 2],
    ['map', 2],
    ['range', 2],
    ['reverse', 1],
    ['sort', 2],
    ['sortWith', 3],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const index = ({ ast, scopeManager }: SourceCode): ReadonlyMap<ESTree.Node, Reference> => indexes.getOrInsertComputed(ast, () => new Map(scopeManager.scopes.flatMap(({ references }) => references.map((reference) => [reference.identifier, reference]))));

const evaluate = (sourceCode: SourceCode, node: ESTree.Node, seen: ReadonlySet<ESTree.Node>): Static | undefined => {
    const held = Nodes.unwrap(node);
    return seen.has(held) ? undefined : READERS[held.type]?.(sourceCode, held, new Set([...seen, held]));
};

const READERS: Partial<Record<ESTree.Node['type'], (sourceCode: SourceCode, node: ESTree.Node, seen: ReadonlySet<ESTree.Node>) => Static | undefined>> = {
    Literal: (_sourceCode, node) => (node.type === 'Literal' && !('regex' in node) ? { value: node.value } : undefined),
    TemplateLiteral: (_sourceCode, node) => {
        const cooked = node.type === 'TemplateLiteral' && node.expressions.length === 0 ? node.quasis[0]?.value.cooked : undefined;
        return cooked === undefined || cooked === null ? undefined : { value: cooked };
    },
    UnaryExpression: (sourceCode, node, seen) => {
        const expression = node.type === 'UnaryExpression' && (node.operator === '-' || node.operator === '!') ? node : undefined;
        const operand = expression === undefined ? undefined : evaluate(sourceCode, expression.argument, seen);
        const truth = operand === undefined ? undefined : Boolean(operand.value);
        const negated = expression?.operator === '!' && truth !== undefined ? { value: !truth } : undefined;
        const number = operand?.value;
        return negated ?? (typeof number === 'number' || typeof number === 'bigint' ? { value: -number } : undefined);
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
    uses: (sourceCode: SourceCode, node: ESTree.Node): readonly ESTree.Node[] => {
        const { parent } = node;
        const wrapper = parent !== null && (parent.type === 'TSAsExpression' || parent.type === 'TSSatisfiesExpression' || parent.type === 'TSNonNullExpression' || parent.type === 'TSInstantiationExpression') && parent.expression === node;
        const alias = parent?.type === 'VariableDeclarator' && parent.id.type === 'Identifier' && parent.init === node && parent.parent.type === 'VariableDeclaration' && (parent.parent.kind === 'const' || parent.parent.kind === 'let') ? parent : undefined;
        const declaration = node.type === 'FunctionDeclaration' ? node : alias;
        const declared = declaration === undefined ? [] : sourceCode.getDeclaredVariables(declaration);
        return [
            node,
            ...(wrapper ? Scopes.uses(sourceCode, parent) : []),
            ...declared.filter(({ identifiers, references }) => identifiers.some((identifier) => identifier === declaration?.id) && references.every((reference) => reference.init || !reference.isWrite())).flatMap((binding) => Scopes.reads(binding).flatMap((read) => Scopes.uses(sourceCode, read))),
        ];
    },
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
    array: (sourceCode: SourceCode, node: ESTree.Node, mode: 'array' | 'fresh' = 'array'): boolean => {
        const subject = Nodes.unwrap(node);
        const origin = Scopes.origin(sourceCode, subject);
        const initial = origin === subject || (origin !== undefined && origin.range[1] <= subject.range[0]) ? origin : undefined;
        const value = initial?.type === 'AwaitExpression' ? Nodes.unwrap(initial.argument) : initial;
        const awaited = value !== initial;
        const construction = value?.type === 'CallExpression' || value?.type === 'NewExpression' ? value : undefined;
        const callee = construction?.callee;
        const method = Nodes.key(callee);
        const member = Members.of(sourceCode, callee);
        const arity = member?.module === 'Array' && construction?.type === 'CallExpression' ? construction.arguments.length : undefined;
        const input = construction?.arguments[0];
        const built = member === undefined ? undefined : ARRAY_BUILDERS.get(member.name);
        const converted = member?.name === 'fromIterable' && arity === 1;
        const independentlyOwned = input?.type === 'NewExpression' && ['Set', 'Map'].some((name) => Scopes.isGlobal(sourceCode, input.callee, name));
        const annotation = mode === 'fresh' ? undefined : Scopes.definition(Scopes.resolve(sourceCode, subject))?.name.typeAnnotation?.typeAnnotation;
        const type = annotation?.type === 'TSTypeOperator' && annotation.operator === 'readonly' ? annotation.typeAnnotation : annotation;
        const named = type?.type === 'TSTypeReference' && type.typeName.type === 'Identifier' ? type.typeName.name : undefined;
        return (
            (!awaited && value?.type === 'ArrayExpression') ||
            (callee !== undefined && !awaited && Scopes.isGlobal(sourceCode, callee, 'Array')) ||
            (callee?.type === 'MemberExpression' && method !== undefined && ((Scopes.isGlobal(sourceCode, callee.object, 'Array') && (awaited ? method === 'fromAsync' : method === 'from' || method === 'of')) || (!awaited && ARRAY_COPIES.has(method) && Scopes.array(sourceCode, callee.object)))) ||
            (!awaited && arity !== undefined && ((built !== undefined && arity >= built) || (converted && (mode === 'array' || independentlyOwned || (input !== undefined && Scopes.array(sourceCode, input, 'fresh')))))) ||
            type?.type === 'TSArrayType' ||
            type?.type === 'TSTupleType' ||
            ((named === 'Array' || named === 'ReadonlyArray') && !Scopes.binds(sourceCode.getScope(subject), named))
        );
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
        const subject = node.type === 'MemberExpression' ? Scopes.origin(sourceCode, node.object) : node;
        const definition = subject === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, subject));
        const specifier = definition?.type === 'ImportBinding' ? definition.node : undefined;
        const declaration = specifier?.parent;
        const isModule = specifier?.type === 'ImportNamespaceSpecifier' || specifier?.type === 'ImportDefaultSpecifier';
        const direct = node.type === 'Identifier' && specifier?.type === 'ImportSpecifier' && specifier.importKind !== 'type' ? specifier.imported : undefined;
        const name = (isModule && node.type === 'MemberExpression' ? Nodes.key(node) : undefined) ?? (direct?.type === 'Identifier' ? direct.name : direct?.value);
        return declaration?.type === 'ImportDeclaration' && declaration.importKind !== 'type' && name !== undefined ? { source: declaration.source.value, name } : undefined;
    },
    builtin: (sourceCode: SourceCode, node: ESTree.Node | undefined) => {
        const callee = Scopes.origin(sourceCode, node);
        const member = callee === undefined ? undefined : Scopes.imported(sourceCode, callee);
        const owner = member === undefined && callee?.type === 'MemberExpression' ? Scopes.origin(sourceCode, callee.object) : undefined;
        const namespace = owner === undefined ? undefined : Scopes.imported(sourceCode, owner);
        const specifier = (member ?? namespace)?.source;
        const source = specifier !== undefined && isBuiltin(specifier) ? specifier.replace(/^node:/u, '') : undefined;
        const promises = source === 'fs' && namespace?.name === 'promises';
        const name = member?.name ?? (promises || (source === 'timers/promises' && namespace?.name === 'scheduler') ? Nodes.key(callee) : undefined);
        return name !== undefined && source !== undefined ? { source: promises ? 'fs/promises' : source, name } : undefined;
    },
    isUrl: (sourceCode: SourceCode, node: ESTree.Node): boolean => {
        const value = Scopes.origin(sourceCode, node);
        const member = Scopes.builtin(sourceCode, value);
        return (value !== undefined && Scopes.isGlobal(sourceCode, value, 'URL')) || (member?.source === 'url' && member.name === 'URL');
    },
    urlInput: (sourceCode: SourceCode, node: ESTree.Node | undefined) => {
        const call = node?.type === 'NewExpression' || node?.type === 'CallExpression' ? node : undefined;
        const method = call?.callee.type === 'MemberExpression' && Nodes.key(call.callee) === 'parse' ? call.callee.object : undefined;
        const constructor = call?.type === 'NewExpression' ? call.callee : method;
        return constructor !== undefined && Scopes.isUrl(sourceCode, constructor) ? call?.arguments : undefined;
    },
    isGlobal: (sourceCode: SourceCode, node: ESTree.Node, name: string): boolean => {
        const global = (identifier: ESTree.Node, named: string): boolean => identifier.type === 'Identifier' && identifier.name === named && (Scopes.resolve(sourceCode, identifier)?.defs.length ?? 0) === 0;
        return global(node, name) || (node.type === 'MemberExpression' && Nodes.key(node) === name && (global(node.object, 'globalThis') || global(node.object, 'window')));
    },
    value: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Static | undefined => (node === null || node === undefined ? undefined : evaluate(sourceCode, node, new Set())),
    key: (sourceCode: SourceCode, node: ESTree.Node): string | undefined => {
        const named = Nodes.key(node);
        const keyed = Nodes.is('MemberExpression', 'MethodDefinition', 'Property', 'PropertyDefinition')(node) && node.computed ? node : undefined;
        const value = keyed === undefined || named !== undefined ? undefined : Scopes.value(sourceCode, keyed.type === 'MemberExpression' ? keyed.property : keyed.key);
        return named ?? (value === undefined ? undefined : String(value.value));
    },
    same: (sourceCode: SourceCode, left: ESTree.Node, right: ESTree.Node): boolean => {
        const value = Scopes.value(sourceCode, left);
        const other = value === undefined ? undefined : Scopes.value(sourceCode, right);
        return Nodes.equal(sourceCode, left, right) || (value !== undefined && other !== undefined && Object.is(value.value, other.value));
    },
    isFixed: (variable: Variable | undefined): variable is Variable => variable?.references.every((reference) => reference.init || !reference.isWrite()) === true,
    bound: (sourceCode: SourceCode, init: ESTree.Node | null | undefined): Variable | undefined => {
        const declarator = init?.parent;
        return declarator?.type === 'VariableDeclarator' && declarator.init === init && declarator.id.type === 'Identifier' && declarator.parent.type === 'VariableDeclaration' && declarator.parent.kind === 'const' ? sourceCode.getDeclaredVariables(declarator)[0] : undefined;
    },
    annotation: (sourceCode: SourceCode, node: ESTree.Node | undefined): ESTree.TSType | undefined => (node === undefined ? undefined : Nodes.annotation(Scopes.definition(Scopes.resolve(sourceCode, node))?.name)),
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
