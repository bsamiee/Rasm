import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SQL = 'effect/sql';
const SERVICES = new Map([
    [SQL, 'SqlClient'],
    ['@effect/sql-clickhouse', 'ClickhouseClient'],
    ['@effect/sql-d1', 'D1Client'],
    ['@effect/sql-libsql', 'LibsqlClient'],
    ['@effect/sql-mssql', 'MssqlClient'],
    ['@effect/sql-mysql2', 'MysqlClient'],
    ['@effect/sql-pg', 'PgClient'],
    ['@effect/sql-pglite', 'PgliteClient'],
    ['@effect/sql-sqlite-bun', 'SqliteClient'],
    ['@effect/sql-sqlite-do', 'SqliteClient'],
    ['@effect/sql-sqlite-node', 'SqliteClient'],
    ['@effect/sql-sqlite-wasm', 'SqliteClient'],
]);
const CONTEXT = { Context: ['get', 'getUnsafe'] };
const EFFECT_ALL = { Effect: ['all'] };
const STATEMENT = { Statement: ['statement'] };
const USING_CLIENT = new Set(['use', 'useSync']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const implementation = (source: string): string | undefined => {
    const boundary = source.lastIndexOf('/');
    const namespace = SERVICES.get(source.slice(0, boundary));
    return namespace === source.slice(boundary + 1) ? namespace : undefined;
};

const service = (sourceCode: SourceCode, node: ESTree.Node | undefined): boolean => {
    const member = Members.of(sourceCode, Scopes.origin(sourceCode, node));
    return member !== undefined && member.module === member.name && (SERVICES.get(member.source) ?? implementation(member.source)) === member.name;
};

const qualified = (sourceCode: SourceCode, annotation: ESTree.TSType | null | undefined) => {
    const type = annotation?.type === 'TSTypeReference' ? annotation.typeName : undefined;
    const qualifier = type?.type === 'TSQualifiedName' ? type.left : type;
    const local = qualifier?.type === 'TSQualifiedName' ? qualifier.left : qualifier;
    const specifier = local?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, local))?.node : undefined;
    const source = specifier?.parent?.type === 'ImportDeclaration' ? specifier.parent.source.value : undefined;
    const direct = qualifier?.type === 'Identifier' && specifier?.type === 'ImportSpecifier' && specifier.imported.type === 'Identifier' ? specifier.imported.name : undefined;
    const root = qualifier?.type === 'TSQualifiedName' && specifier?.type === 'ImportNamespaceSpecifier' ? qualifier.right.name : undefined;
    const driver = source === undefined ? undefined : implementation(source);
    const name = type?.type === 'TSQualifiedName' ? type.right.name : undefined;
    const owner = root ?? direct ?? driver;
    return [source, owner, name ?? (driver === undefined ? undefined : direct), driver] as const;
};

const sqlType = (sourceCode: SourceCode, annotation: ESTree.TSType | null | undefined): boolean => {
    const [source, owner, name, driver] = qualified(sourceCode, annotation);
    return (
        (source === SQL && ((owner === 'SqlClient' && name === 'Base') || (owner === 'Statement' && name === 'Constructor'))) ||
        (source !== undefined && owner === name && owner !== undefined && (SERVICES.get(source) ?? driver) === owner) ||
        (annotation?.type === 'TSIntersectionType' && annotation.types.some((entry) => sqlType(sourceCode, entry))) ||
        (annotation?.type === 'TSParenthesizedType' && sqlType(sourceCode, annotation.typeAnnotation))
    );
};

const receiver = (sourceCode: SourceCode, node: ESTree.Node | undefined, seen: readonly ESTree.Node[] = []): boolean => {
    const origin = Scopes.origin(sourceCode, node);
    const binding = node?.type === 'Identifier' ? Scopes.resolve(sourceCode, node) : undefined;
    const definition = Scopes.definition(binding);
    const stable = binding !== undefined && !binding.references.some((reference) => !reference.init && reference.isWrite());
    const callback = definition?.type === 'Parameter' && Nodes.isCallable(definition.node) && definition.node.params[0] === definition.name ? definition.node : undefined;
    const use = callback?.parent.type === 'CallExpression' && callback.parent.arguments[0] === callback ? callback.parent.callee : undefined;
    const bindingPattern = definition?.node.type === 'VariableDeclarator' && definition.node.parent.type === 'VariableDeclaration' && definition.node.parent.kind === 'const' ? definition.node : undefined;
    const pattern = bindingPattern?.id;
    const yielded = bindingPattern?.init;
    const packed = (pattern?.type === 'ArrayPattern' || pattern?.type === 'ObjectPattern') && yielded?.type === 'YieldExpression' && yielded.delegate ? yielded.argument : undefined;
    const batch = packed?.type === 'CallExpression' && packed.arguments.length === 1 && Members.is(sourceCode, packed.callee, EFFECT_ALL) ? packed.arguments[0] : undefined;
    const index = pattern?.type === 'ArrayPattern' ? pattern.elements.indexOf(definition?.name ?? null) : -1;
    const key = pattern?.type === 'ObjectPattern' ? Nodes.key(pattern.properties.find((property) => property.type === 'Property' && property.value === definition?.name)) : undefined;
    const array = batch?.type === 'ArrayExpression' && index >= 0 && batch.elements.slice(0, index).every((entry) => entry?.type !== 'SpreadElement') ? batch.elements[index] : undefined;
    const record = batch?.type === 'ObjectExpression' && key !== undefined ? Scopes.property(sourceCode, batch, key) : undefined;
    const unwrapped = (origin?.type === 'CallExpression' && origin.callee.type === 'MemberExpression' && Nodes.key(origin.callee) === 'withoutTransforms' ? origin.callee.object : undefined) ?? (origin?.type === 'MemberExpression' && Nodes.key(origin) === 'safe' ? origin.object : undefined);
    return (
        origin !== undefined &&
        !seen.includes(origin) &&
        ((origin.type === 'YieldExpression' && origin.delegate && service(sourceCode, origin.argument ?? undefined)) ||
            (origin.type === 'CallExpression' && Members.is(sourceCode, origin.callee, CONTEXT) && service(sourceCode, origin.arguments[1])) ||
            (stable && (sqlType(sourceCode, definition?.name.typeAnnotation?.typeAnnotation) || (use?.type === 'MemberExpression' && USING_CLIENT.has(Nodes.key(use) ?? '') && service(sourceCode, use.object)) || service(sourceCode, array ?? record ?? undefined))) ||
            (origin.type === 'Identifier' && node !== undefined && origin !== node && receiver(sourceCode, origin, [...seen, node])) ||
            (unwrapped !== undefined && receiver(sourceCode, unwrapped, [...seen, origin])))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const proofs = Rule.family(import.meta.url, {
    'no-asserted-row-type': {
        type: 'problem',
        description: 'Report SQL row types asserted with a type argument',
        messages: { asserted: 'Decode rows with `SqlSchema.findAll`, `findOne`, `findOneOption`, or `findNonEmpty`' },
        check: {
            TSTypeParameterInstantiation: (node, { sourceCode }) => {
                const {
                    parent,
                    params: [row],
                } = node;
                const call = parent.type === 'CallExpression' ? parent.callee : undefined;
                const template = parent.type === 'TaggedTemplateExpression' ? parent.tag : undefined;
                const value = parent.type === 'TSInstantiationExpression' ? parent.expression : undefined;
                const callee = call ?? template ?? value;
                const shape = row?.type === 'TSTypeLiteral' && row.members.length === 1 ? row.members[0] : undefined;
                const open = shape?.type === 'TSIndexSignature' && shape.parameters[0]?.typeAnnotation.typeAnnotation.type === 'TSStringKeyword' && shape.typeAnnotation.typeAnnotation.type === 'TSUnknownKeyword';
                const asserted = callee !== undefined && row !== undefined && row.type !== 'TSObjectKeyword' && (row.type !== 'TSTypeLiteral' || row.members.length > 0) && !open;
                const [source, owner, name] = asserted ? qualified(sourceCode, row) : [];
                const defaultRow = source === SQL && owner === 'SqlConnection' && name === 'Row';
                const origin = Scopes.origin(sourceCode, asserted && !defaultRow ? callee : undefined);
                const input = origin?.type === 'MemberExpression' && Nodes.key(origin) === 'unsafe' ? origin.object : callee;
                return origin !== undefined && ((Members.of(sourceCode, origin)?.source === SQL && Members.is(sourceCode, origin, STATEMENT)) || receiver(sourceCode, input)) ? [{ node, messageId: 'asserted' }] : [];
            },
        },
    },
    'no-unchecked-type-predicate': {
        type: 'problem',
        description: 'Report a type predicate over a type parameter the caller chooses and no argument checks',
        messages: { unchecked: 'Derive `{{name}}` from an input the predicate can verify' },
        check: {
            'TSTypeAnnotation > TSTypePredicate': (node, { sourceCode }) => {
                const owner = node.type === 'TSTypePredicate' ? node.parent.parent : null;
                const body = Nodes.isCallable(owner) ? owner.body : null;
                const parameters = Nodes.isCallable(owner) && body !== null ? (owner.typeParameters?.params ?? []) : [];
                const generics = parameters.flatMap((parameter) => sourceCode.getDeclaredVariables(parameter).map((variable) => ({ parameter, variable, reads: Scopes.reads(variable) })));
                const bindings = generics.length > 0 && Nodes.isCallable(owner) ? sourceCode.getDeclaredVariables(owner).filter(({ defs }) => defs.some(({ type }) => type === 'Parameter')) : [];
                const witnessed =
                    body === null || !Nodes.isCallable(owner)
                        ? []
                        : owner.params.filter((param) => {
                              const annotation = 'typeAnnotation' in param ? param.typeAnnotation?.typeAnnotation : undefined;
                              const type = annotation?.type === 'TSTypeOperator' && annotation.operator === 'readonly' ? annotation.typeAnnotation : annotation;
                              const named = type?.type === 'TSTypeReference' && type.typeName.type === 'Identifier' ? type.typeName : undefined;
                              const array = type?.type === 'TSArrayType' || type?.type === 'TSTupleType' || (named !== undefined && (named.name === 'Array' || named.name === 'ReadonlyArray') && !Scopes.binds(sourceCode.getScope(named), named.name));
                              const predicate = type?.type === 'TSFunctionType' && type.returnType.typeAnnotation.type === 'TSTypePredicate' && !type.returnType.typeAnnotation.asserts;
                              const erased = (type?.type === 'TSUnionType' && type.types.some(Nodes.is('TSUnknownKeyword', 'TSAnyKeyword'))) || (type?.type === 'TSIntersectionType' && type.types.some(Nodes.is('TSAnyKeyword')));
                              const explicitThis = param.type === 'Identifier' && param.name === 'this';
                              return (
                                  !erased &&
                                  ((explicitThis &&
                                      Nodes.has(sourceCode, body, {
                                          matches: Nodes.is('ThisExpression'),
                                          enters: (child) => !Nodes.is('FunctionDeclaration', 'FunctionExpression', 'ClassDeclaration', 'ClassExpression')(child),
                                      })) ||
                                      bindings.some(
                                          ({ identifiers, references }) =>
                                              identifiers.some((identifier) => Nodes.contains(param, identifier)) &&
                                              references.some((reference) => {
                                                  const {
                                                      identifier,
                                                      identifier: { parent },
                                                  } = reference;
                                                  const discarded =
                                                      parent.type === 'ExpressionStatement' ||
                                                      (parent.type === 'UnaryExpression' && (parent.operator === 'void' || parent.operator === 'typeof')) ||
                                                      (array && parent.type === 'MemberExpression' && parent.object === identifier && Nodes.key(parent) === 'length') ||
                                                      (predicate && parent.type === 'CallExpression' && parent.callee === identifier && (parent.parent.type === 'ExpressionStatement' || (parent.parent.type === 'UnaryExpression' && parent.parent.operator === 'void')));
                                                  return reference.isRead() && !discarded && parent.type !== 'TSTypeQuery' && parent.type !== 'TSQualifiedName' && Nodes.contains(body, identifier);
                                              }),
                                      ))
                              );
                          });
                const checked = (parameter: (typeof parameters)[number], seen: ReadonlySet<typeof parameter> = new Set()): boolean => {
                    const reads = generics.find((entry) => entry.parameter === parameter)?.reads ?? [];
                    return (
                        !seen.has(parameter) &&
                        (witnessed.some((param) => reads.some((read) => Nodes.contains(param, read))) || parameters.some((other) => other.constraint !== null && reads.some((read) => other.constraint !== null && Nodes.contains(other.constraint, read)) && checked(other, new Set([...seen, parameter]))))
                    );
                };
                return generics.flatMap(({ parameter, variable, reads }) => (parameter.constraint?.type !== 'TSNeverKeyword' && reads.some((read) => Nodes.contains(node, read)) && !checked(parameter) ? [{ node: parameter, messageId: 'unchecked', data: { name: variable.name } }] : []));
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { proofs };
