import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly key: string | undefined; readonly node: ESTree.Node; readonly value: ESTree.Node };
type Exported = { readonly name: string; readonly node: ESTree.Node; readonly declared: ESTree.Node | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const listCache = new WeakMap<ESTree.Program, readonly Exported[]>();
const memberCache = new WeakMap<ESTree.Program, readonly Member[]>();
const memberValueCache = new WeakMap<ESTree.Program, ReadonlySet<ESTree.Node>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPublic = (node: ESTree.Node): boolean => (!('accessibility' in node) || (node.accessibility !== 'private' && node.accessibility !== 'protected')) && (!('key' in node) || node.key.type !== 'PrivateIdentifier');

const fields = (sourceCode: SourceCode, input: ESTree.Node): readonly (Member | null)[] => {
    const node = Scopes.origin(sourceCode, input, 'unescaped');
    const method = node?.type === 'CallExpression' && node.callee.type === 'MemberExpression' && !node.optional && !node.callee.optional && Scopes.isGlobal(sourceCode, node.callee.object, 'Object') ? Nodes.key(node.callee) : undefined;
    const inputs = node?.type === 'CallExpression' && method !== undefined ? node.arguments : [];
    const target = method === 'assign' ? Scopes.origin(sourceCode, inputs[0], 'unescaped') : undefined;
    const plain = target?.type === 'ObjectExpression' && target.properties.every((property) => property.type === 'Property' && property.kind === 'init' && Nodes.key(property) !== undefined && Nodes.key(property) !== '__proto__');
    const entries =
        node?.type === 'ObjectExpression'
            ? node.properties.flatMap((property): readonly (Member | null)[] => {
                  const key = Nodes.key(property);
                  const value = (property.type === 'Property' && property.kind === 'get' ? Nodes.returned(property.value) : undefined) ?? (property.type === 'Property' && property.kind === 'init' ? property.value : property);
                  const prototype = property.type === 'Property' && !property.computed && !property.shorthand && !property.method && property.kind === 'init' && key === '__proto__';
                  return (property.type === 'SpreadElement' ? fields(sourceCode, property.argument) : undefined) ?? (prototype ? [] : undefined) ?? (key === undefined ? [null] : [{ key, node: property, value }]);
              })
            : undefined;
    return (
        entries ??
        (plain || Nodes.isCallable(target) ? inputs.flatMap((argument) => fields(sourceCode, argument)) : undefined) ??
        (method === 'freeze' && inputs[0] !== undefined ? fields(sourceCode, inputs[0]) : undefined) ??
        (node?.type === 'Identifier' && Scopes.definition(Scopes.resolve(sourceCode, node))?.node.type === 'ImportNamespaceSpecifier' ? [null, { key: undefined, node: input, value: input }] : [null])
    );
};

const EXPORT_READERS: Partial<Record<ESTree.Statement['type'], (sourceCode: SourceCode, statement: ESTree.Statement) => readonly Exported[]>> = {
    ExportDefaultDeclaration: (sourceCode, statement) => {
        const expression = statement.type === 'ExportDefaultDeclaration' ? statement.declaration : undefined;
        const local = expression === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, expression));
        return expression === undefined || expression.type === 'TSInterfaceDeclaration' ? [] : [{ name: 'default', node: statement, declared: local?.node ?? expression }];
    },
    ExportNamedDeclaration: (sourceCode, statement) =>
        statement.type === 'ExportNamedDeclaration' && statement.exportKind !== 'type' && statement.source === null
            ? [
                  ...statement.specifiers.flatMap((specifier) => {
                      const local = Scopes.definition(Scopes.resolve(sourceCode, specifier.local));
                      return specifier.exportKind === 'type' || local?.type === 'ImportBinding' ? [] : [{ name: Exports.name(specifier.exported), node: specifier, declared: local?.node }];
                  }),
                  ...(statement.declaration === null ? [] : sourceCode.getDeclaredVariables(statement.declaration)).flatMap(({ name, defs }) => {
                      const definition = defs.find(({ type, node, parent }) => type !== 'Parameter' && (node === statement.declaration || (type === 'Variable' && parent === statement.declaration)));
                      return definition === undefined ? [] : [{ name, node: definition.name, declared: definition.node }];
                  }),
              ]
            : [],
};

const members = (sourceCode: SourceCode, input: ESTree.Node | null | undefined): readonly Member[] => {
    const node = Scopes.origin(sourceCode, input, 'unescaped');
    const namespace = node?.type === 'TSModuleDeclaration' && !node.declare ? node.body?.body : undefined;
    const candidates = node?.type === 'ObjectExpression' || node?.type === 'CallExpression' ? fields(sourceCode, node) : undefined;
    const own =
        (Nodes.isClass(node)
            ? node.body.body.flatMap((element) => {
                  const value = (element.type === 'PropertyDefinition' && element.static ? element.value : undefined) ?? (element.type === 'MethodDefinition' && element.kind === 'get' ? Nodes.returned(element.value) : undefined);
                  const key = Nodes.key(element);
                  return value !== undefined && key !== undefined && isPublic(element) ? [{ key, node: element, value }] : [];
              })
            : undefined) ??
        namespace?.flatMap((statement) => EXPORT_READERS[statement.type]?.(sourceCode, statement).flatMap(({ name, node: site, declared }) => (declared?.type === 'VariableDeclarator' && declared.init !== null ? [{ key: name, node: node?.parent ?? site, value: declared.init }] : [])) ?? []) ??
        (candidates === undefined ? [] : [...candidates.flatMap((member) => (member !== null && member.key === undefined ? [member] : [])), ...new Map(candidates.slice(candidates.lastIndexOf(null) + 1).flatMap((member) => (member?.key === undefined ? [] : [[member.key, member] as const]))).values()]);
    return node?.type === 'VariableDeclarator' ? members(sourceCode, node.init) : own.flatMap((member) => [member, ...(member.key === undefined ? [] : members(sourceCode, member.value))]);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Exports = {
    name: (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name),
    isPublic,
    list: (sourceCode: SourceCode): readonly Exported[] => listCache.getOrInsertComputed(sourceCode.ast, ({ body }) => body.flatMap((statement) => EXPORT_READERS[statement.type]?.(sourceCode, statement) ?? [])),
    has: (sourceCode: SourceCode, declaration: ESTree.Node): boolean => Exports.list(sourceCode).some(({ declared }) => declared === declaration),
    members: (sourceCode: SourceCode): readonly Member[] =>
        memberCache.getOrInsertComputed(sourceCode.ast, () =>
            Map.groupBy(
                Exports.list(sourceCode)
                    .values()
                    .flatMap(({ declared }) => members(sourceCode, declared)),
                ({ node }) => node,
            )
                .values()
                .flatMap((group) => (group.length === 1 ? group : new Map(group.map((member) => [member.key, member])).values()))
                .toArray(),
        ),
    memberValues: (sourceCode: SourceCode): ReadonlySet<ESTree.Node> => memberValueCache.getOrInsertComputed(sourceCode.ast, () => new Set(Exports.members(sourceCode).map(({ value }) => value))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Exports };
