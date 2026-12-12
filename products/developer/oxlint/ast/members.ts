import type { Definition, ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FAMILY = /^(?:effect|@effect\/[^/]+)(?:\/|$)/u;
const MODULE = /^[A-Z]/u;
const indexes = new WeakMap<ESTree.Program, ReadonlyMap<ESTree.Node, { readonly module: string; readonly name: string }>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (module: string, node: ESTree.Node): readonly [ESTree.Node, { readonly module: string; readonly name: string }] => {
    const { parent } = node;
    const isOwner = (parent?.type === 'TSQualifiedName' && parent.left === node) || (parent?.type === 'MemberExpression' && parent.object === node);
    const name = isOwner ? Nodes.key(parent) : undefined;
    const direct = isOwner && name !== undefined ? ([parent, { module, name }] as const) : ([node, { module, name: '' }] as const);
    return isOwner && name !== undefined && module === '' && MODULE.test(name) ? read(name, parent) : direct;
};

const imported = (source: string, specifier: Definition['node'], identifier: ESTree.Node): readonly [ESTree.Node, { readonly module: string; readonly name: string }] => {
    const file = source.slice(source.lastIndexOf('/') + 1);
    const module = MODULE.test(file) ? file : '';
    const importedNode = specifier.type === 'ImportSpecifier' ? specifier.imported : undefined;
    const literalName = importedNode?.type === 'Literal' ? importedNode.value : undefined;
    const name = importedNode?.type === 'Identifier' ? importedNode.name : literalName;
    const owner = source === 'effect' ? 'Function' : module;
    const fromNamespace = name !== undefined && module === '' && MODULE.test(name) ? read(name, identifier) : undefined;
    const direct: readonly [ESTree.Node, { readonly module: string; readonly name: string }] = name === undefined ? read(module, identifier) : [identifier, { module: owner, name }];
    return fromNamespace ?? direct;
};

const index = ({ ast, getDeclaredVariables }: SourceCode): ReadonlyMap<ESTree.Node, { readonly module: string; readonly name: string }> =>
    indexes.getOrInsertComputed(
        ast,
        ({ body }) =>
            new Map(
                body
                    .filter((statement) => statement.type === 'ImportDeclaration')
                    .filter(({ source }) => FAMILY.test(source.value))
                    .flatMap((declaration) => getDeclaredVariables(declaration).flatMap(({ defs: [definition], references }) => (definition === undefined ? [] : references.map(({ identifier }) => imported(declaration.source.value, definition.node, identifier))))),
            ),
    );

const isSelected = (member: { readonly module: string; readonly name: string } | undefined, selector: Record<string, readonly string[] | RegExp>): boolean => {
    const names = member === undefined ? undefined : selector[member.module];
    return member !== undefined && names !== undefined && (names instanceof RegExp ? names.test(member.name) : names.includes(member.name));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Members = {
    of: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): { readonly module: string; readonly name: string } | undefined => (node === null || node === undefined ? undefined : index(sourceCode).get(node)),
    is: (sourceCode: SourceCode, node: ESTree.Node | null | undefined, selector: Record<string, readonly string[] | RegExp>): boolean => isSelected(Members.of(sourceCode, node), selector),
    uses: (sourceCode: SourceCode, selector: Record<string, readonly string[] | RegExp>): readonly ESTree.Node[] =>
        index(sourceCode)
            .entries()
            .filter(([, member]) => isSelected(member, selector))
            .map(([node]) => node)
            .toArray(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Members };
