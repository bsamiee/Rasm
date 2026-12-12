import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [TYPES] ---------------------------------------------------------------------------

type Export = { readonly name: string; readonly node: ESTree.Node; readonly declared: ESTree.Node | undefined };
type Member = { readonly key: string; readonly node: ESTree.Node; readonly value: ESTree.Node; readonly nested: boolean };

// --- [CONSTANTS] -----------------------------------------------------------------------

const indexes = new WeakMap<ESTree.Program, readonly Member[]>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const held = (node: ESTree.Node, value: ESTree.Node, nested: boolean): readonly Member[] => {
    const key = Nodes.key(node);
    return key === undefined ? [] : [{ key, node, value, nested }, ...members(value, true)];
};

const members = (node: ESTree.Node | null | undefined, nested: boolean): readonly Member[] => {
    const holder = node === null || node === undefined ? undefined : Nodes.unwrap(node);
    if (holder?.type === 'ObjectExpression') {
        return holder.properties.flatMap((property) => (property.type === 'Property' && property.kind === 'init' && !property.method ? held(property, property.value, nested) : []));
    }
    if (holder?.type === 'ClassDeclaration' || holder?.type === 'ClassExpression') {
        return holder.body.body.flatMap((element) => (element.type === 'PropertyDefinition' && element.static && element.value !== null ? held(element, element.value, nested) : []));
    }
    const children = holder?.type === 'CallExpression' && holder.callee.type === 'MemberExpression' && Nodes.key(holder.callee) === 'assign' ? holder.arguments : [];
    return holder?.type === 'VariableDeclarator' ? members(holder.init, nested) : children.flatMap((argument) => members(argument, nested));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Exports = {
    name: (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name),
    list: (sourceCode: SourceCode): readonly Export[] =>
        sourceCode.ast.body.flatMap((statement): readonly Export[] => {
            if (statement.type === 'ExportDefaultDeclaration') {
                return [{ name: 'default', node: statement, declared: Scopes.definition(Scopes.resolve(sourceCode, statement.declaration))?.node ?? statement.declaration }];
            }
            if (statement.type !== 'ExportNamedDeclaration' || statement.exportKind === 'type') {
                return [];
            }
            return [
                ...statement.specifiers.filter(({ exportKind }) => exportKind !== 'type').map((specifier) => ({ name: Exports.name(specifier.exported), node: specifier, declared: Scopes.definition(Scopes.resolve(sourceCode, specifier.local))?.node })),
                ...(statement.declaration === null ? [] : sourceCode.getDeclaredVariables(statement.declaration).filter(Scopes.isModuleLevel)).map(({ name, defs: [definition] }) => ({ name, node: definition?.name ?? statement, declared: definition?.node })),
            ];
        }),
    members: (sourceCode: SourceCode): readonly Member[] => indexes.getOrInsertComputed(sourceCode.ast, () => Exports.list(sourceCode).flatMap(({ declared }) => members(declared, false))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Exports };
