import type { Definition, ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly module: string; readonly name: string };
type Selector = Readonly<Record<string, readonly string[] | RegExp>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const FAMILY = /^(?:effect|@effect\/[^/]+)(?:\/|$)/u;
const MODULE = /^[A-Z]/u;
const indexes = new WeakMap<ESTree.Program, ReadonlyMap<ESTree.Node, Member>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (module: string, node: ESTree.Node): readonly [ESTree.Node, Member] => {
    const { parent } = node;
    const isOwner = (parent?.type === 'TSQualifiedName' && parent.left === node) || (parent?.type === 'MemberExpression' && parent.object === node);
    const name = isOwner ? Nodes.key(parent) : undefined;
    if (!isOwner || name === undefined) {
        return [node, { module, name: '' }];
    }
    return module === '' && MODULE.test(name) ? read(name, parent) : [parent, { module, name }];
};

const imported = (source: string, specifier: Definition['node'], identifier: ESTree.Node): readonly [ESTree.Node, Member] => {
    const file = source.slice(source.lastIndexOf('/') + 1);
    const module = MODULE.test(file) ? file : '';
    if (specifier.type !== 'ImportSpecifier') {
        return read(module, identifier);
    }
    const name = specifier.imported.type === 'Literal' ? specifier.imported.value : specifier.imported.name;
    if (module === '' && MODULE.test(name)) {
        return read(name, identifier);
    }
    return [identifier, { module: source === 'effect' ? 'Function' : module, name }];
};

const index = ({ ast, getDeclaredVariables }: SourceCode): ReadonlyMap<ESTree.Node, Member> =>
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

const isSelected = (member: Member | undefined, selector: Selector): boolean => {
    const names = member === undefined ? undefined : selector[member.module];
    return member !== undefined && names !== undefined && (names instanceof RegExp ? names.test(member.name) : names.includes(member.name));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Members = {
    of: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Member | undefined => (node === null || node === undefined ? undefined : index(sourceCode).get(node)),
    is: (sourceCode: SourceCode, node: ESTree.Node | null | undefined, selector: Selector): boolean => isSelected(Members.of(sourceCode, node), selector),
    uses: (sourceCode: SourceCode, selector: Selector): readonly ESTree.Node[] =>
        index(sourceCode)
            .entries()
            .filter(([, member]) => isSelected(member, selector))
            .map(([node]) => node)
            .toArray(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Members };
