import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly key: string; readonly node: ESTree.Node; readonly value: ESTree.Node; readonly nested: boolean };
type Exported = { readonly name: string; readonly node: ESTree.Node; readonly declared: ESTree.Node | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const listCache = new WeakMap<ESTree.Program, readonly Exported[]>();
const memberCache = new WeakMap<ESTree.Program, readonly Member[]>();
const memberValueCache = new WeakMap<ESTree.Program, ReadonlySet<ESTree.Node>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const held = (node: ESTree.Node, value: ESTree.Node | null | undefined, nested: boolean): readonly Member[] => {
    const key = Nodes.key(node);
    return key === undefined || value === null || value === undefined ? [] : [{ key, node, value, nested }, ...members(value, true)];
};

const classMembers = (holder: ESTree.Class, nested: boolean): readonly Member[] =>
    holder.body.body.flatMap((element) => [
        ...(element.type === 'PropertyDefinition' && element.static ? held(element, element.value, nested) : []),
        ...(element.type === 'MethodDefinition' && element.kind === 'get' ? held(element, Nodes.returned(element.value), nested) : []),
    ]);

const MEMBER_READERS: Partial<Record<ESTree.Node['type'], (holder: ESTree.Node, nested: boolean) => readonly Member[]>> = {
    ObjectExpression: (holder, nested) => (holder.type === 'ObjectExpression' ? holder.properties.flatMap((property) => (property.type === 'Property' && property.kind === 'init' && !property.method ? held(property, property.value, nested) : [])) : []),
    ClassDeclaration: (holder, nested) => (holder.type === 'ClassDeclaration' ? classMembers(holder, nested) : []),
    ClassExpression: (holder, nested) => (holder.type === 'ClassExpression' ? classMembers(holder, nested) : []),
    VariableDeclarator: (holder, nested) => (holder.type === 'VariableDeclarator' ? members(holder.init, nested) : []),
    CallExpression: (holder, nested) => (holder.type === 'CallExpression' && holder.callee.type === 'MemberExpression' && Nodes.key(holder.callee) === 'assign' ? holder.arguments.flatMap((argument) => members(argument, nested)) : []),
};

const members = (node: ESTree.Node | null | undefined, nested: boolean): readonly Member[] => {
    const holder = node === null || node === undefined ? undefined : Nodes.unwrap(node);
    return holder === undefined ? [] : (MEMBER_READERS[holder.type]?.(holder, nested) ?? []);
};

const EXPORT_READERS: Partial<Record<ESTree.Statement['type'], (sourceCode: SourceCode, statement: ESTree.Statement) => readonly Exported[]>> = {
    ExportDefaultDeclaration: (sourceCode, statement) => (statement.type === 'ExportDefaultDeclaration' ? [{ name: 'default', node: statement, declared: Scopes.definition(Scopes.resolve(sourceCode, statement.declaration))?.node ?? statement.declaration }] : []),
    ExportNamedDeclaration: (sourceCode, statement) =>
        statement.type === 'ExportNamedDeclaration' && statement.exportKind !== 'type'
            ? [
                  ...statement.specifiers.filter(({ exportKind }) => exportKind !== 'type').map((specifier) => ({ name: Exports.name(specifier.exported), node: specifier, declared: Scopes.definition(Scopes.resolve(sourceCode, specifier.local))?.node })),
                  ...(statement.declaration === null ? [] : sourceCode.getDeclaredVariables(statement.declaration).filter(Scopes.isModuleLevel)).map(({ name, defs: [definition] }) => ({
                      name,
                      node: definition?.name ?? statement,
                      declared: definition?.node,
                  })),
              ]
            : [],
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Exports = {
    name: (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name),
    list: (sourceCode: SourceCode): readonly Exported[] => listCache.getOrInsertComputed(sourceCode.ast, ({ body }) => body.flatMap((statement) => EXPORT_READERS[statement.type]?.(sourceCode, statement) ?? [])),
    has: (sourceCode: SourceCode, declaration: ESTree.Node): boolean => Exports.list(sourceCode).some(({ declared }) => declared === declaration),
    members: (sourceCode: SourceCode): readonly Member[] => memberCache.getOrInsertComputed(sourceCode.ast, () => Exports.list(sourceCode).flatMap(({ declared }) => members(declared, false))),
    memberValues: (sourceCode: SourceCode): ReadonlySet<ESTree.Node> => memberValueCache.getOrInsertComputed(sourceCode.ast, () => new Set(Exports.members(sourceCode).map(({ value }) => value))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Exports };
