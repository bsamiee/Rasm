import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly module: string; readonly name: string; readonly source: string };
type Selector = Readonly<Record<string, readonly string[] | RegExp>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const FAMILY = /^(?:effect|@effect\/[^\/]+)(?:\/|$)/v;
const MODULE = /^[A-Z]/v;
const indexes = new WeakMap<ESTree.Program, { readonly nodes: ReadonlyMap<ESTree.Node, Member>; readonly modules: ReadonlyMap<string, readonly (readonly [ESTree.Node, Member])[]> }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (source: string, module: string, node: ESTree.Node): readonly [ESTree.Node, Member] => {
    const { parent } = node;
    const owner = (parent?.type === 'TSQualifiedName' && parent.left === node) || (parent?.type === 'MemberExpression' && parent.object === node) ? parent : node;
    const name = owner === node ? undefined : Nodes.key(owner);
    return module === '' && name !== undefined && MODULE.test(name) ? read(source, name, owner) : [name === undefined ? node : owner, { module, name: name ?? '', source }];
};

const index = (sourceCode: SourceCode) =>
    indexes.getOrInsertComputed(sourceCode.ast, () => {
        const nodes = new Map(
            Members.imports(sourceCode).flatMap(({ module, name, source, variable }) =>
                variable.references.map(({ identifier }): readonly [ESTree.Node, Member] => (name === undefined || (module === '' && MODULE.test(name)) ? read(source, name ?? module, identifier) : [identifier, { module: source === 'effect' ? 'Function' : module, name, source }])),
            ),
        );
        return { nodes, modules: Map.groupBy(nodes, ([, { module }]) => module) };
    });

const isSelected = (member: Member | undefined, selector: Selector): boolean => {
    const names = member === undefined ? undefined : selector[member.module];
    return member !== undefined && names !== undefined && (names instanceof RegExp ? names.test(member.name) : names.includes(member.name));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Members = {
    imports: ({ ast, getDeclaredVariables }: SourceCode) =>
        ast.body
            .filter((statement) => statement.type === 'ImportDeclaration')
            .filter(({ source }) => FAMILY.test(source.value))
            .flatMap((declaration) => {
                const source = declaration.source.value;
                const file = source.slice(source.lastIndexOf('/') + 1);
                return getDeclaredVariables(declaration).flatMap((variable) => {
                    const specifier = variable.defs[0]?.node;
                    const imported = specifier?.type === 'ImportSpecifier' ? specifier.imported : undefined;
                    const typeOnly = declaration.importKind === 'type' || (specifier?.type === 'ImportSpecifier' && specifier.importKind === 'type');
                    return specifier === undefined ? [] : [{ declaration, module: MODULE.test(file) ? file : '', name: imported?.type === 'Literal' ? imported.value : imported?.name, source, specifier, typeOnly, variable }];
                });
            }),
    imported: (sourceCode: SourceCode): boolean => Members.imports(sourceCode).some(({ typeOnly, variable }) => !typeOnly && variable.references.length > 0),
    of: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Member | undefined => (node === null || node === undefined ? undefined : index(sourceCode).nodes.get(node)),
    is: (sourceCode: SourceCode, node: ESTree.Node | null | undefined, selector: Selector): boolean => isSelected(Members.of(sourceCode, node), selector),
    uses: (sourceCode: SourceCode, selector: Selector): readonly ESTree.Node[] =>
        Object.keys(selector)
            .flatMap((module) => index(sourceCode).modules.get(module) ?? [])
            .flatMap(([node, member]) => (isSelected(member, selector) ? [node] : [])),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Members, type Selector };
