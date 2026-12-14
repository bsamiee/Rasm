import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly module: string; readonly name: string; readonly source: string };
type Selector = Readonly<Record<string, readonly string[] | RegExp>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const FAMILY = /^(?:effect|@effect\/[^/]+)(?:\/|$)/u;
const MODULE = /^[A-Z]/u;
const CARRIERS = new Set(['Cache', 'Channel', 'Deferred', 'Effect', 'Fiber', 'FiberHandle', 'FiberMap', 'FiberSet', 'Layer', 'Pool', 'PubSub', 'Queue', 'RcMap', 'Ref', 'Request', 'RequestResolver', 'Resource', 'Schedule', 'ScopedCache', 'Sink', 'Stream', 'SubscriptionRef', 'SynchronizedRef', 'TxRef']);
const indexes = new WeakMap<ESTree.Program, { readonly nodes: ReadonlyMap<ESTree.Node, Member>; readonly modules: ReadonlyMap<string, ReadonlyMap<string, readonly ESTree.Node[]>> }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (source: string, module: string, node: ESTree.Node): readonly [ESTree.Node, Member] => {
    const { parent } = node;
    const isOwner = (parent?.type === 'TSQualifiedName' && parent.left === node) || (parent?.type === 'MemberExpression' && parent.object === node);
    const name = isOwner ? Nodes.key(parent) : undefined;
    const direct = isOwner && name !== undefined ? ([parent, { module, name, source }] as const) : ([node, { module, name: '', source }] as const);
    return isOwner && name !== undefined && module === '' && MODULE.test(name) ? read(source, name, parent) : direct;
};

const index = (sourceCode: SourceCode) =>
    indexes.getOrInsertComputed(sourceCode.ast, () => {
        const nodes = new Map(
            Members.imports(sourceCode).flatMap(({ module, name, source, variable }) =>
                variable.references.map(({ identifier }): readonly [ESTree.Node, Member] => {
                    const direct: readonly [ESTree.Node, Member] = name === undefined ? read(source, module, identifier) : [identifier, { module: source === 'effect' ? 'Function' : module, name, source }];
                    return name !== undefined && module === '' && MODULE.test(name) ? read(source, name, identifier) : direct;
                }),
            ),
        );
        const modules = Map.groupBy(nodes, ([, { module }]) => module);
        return {
            nodes,
            modules: new Map(
                modules.entries().map(([module, entries]) => [
                    module,
                    new Map(
                        Map.groupBy(entries, ([, { name }]) => name)
                            .entries()
                            .map(([name, named]) => [name, named.map(([node]) => node)] as const),
                    ),
                ]),
            ),
        };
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
            .filter(({ importKind, source }) => importKind !== 'type' && FAMILY.test(source.value))
            .flatMap((declaration) => {
                const source = declaration.source.value;
                const file = source.slice(source.lastIndexOf('/') + 1);
                return getDeclaredVariables(declaration).flatMap((variable) => {
                    const specifier = variable.defs[0]?.node;
                    const imported = specifier?.type === 'ImportSpecifier' ? specifier.imported : undefined;
                    return specifier === undefined || (specifier.type === 'ImportSpecifier' && specifier.importKind === 'type') ? [] : [{ declaration, module: MODULE.test(file) ? file : '', name: imported?.type === 'Literal' ? imported.value : imported?.name, source, specifier, variable }];
                });
            }),
    of: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Member | undefined => (node === null || node === undefined ? undefined : index(sourceCode).nodes.get(node)),
    carrier: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Member | undefined => {
        const member = Members.of(sourceCode, node);
        return member !== undefined && CARRIERS.has(member.module) ? member : undefined;
    },
    imported: (sourceCode: SourceCode): boolean => index(sourceCode).nodes.size > 0,
    is: (sourceCode: SourceCode, node: ESTree.Node | null | undefined, selector: Selector): boolean => isSelected(Members.of(sourceCode, node), selector),
    isCore: (sourceCode: SourceCode, node: ESTree.Node | null | undefined, selector: Selector): boolean => {
        const member = Members.of(sourceCode, node);
        return member !== undefined && (member.source === 'effect' || member.source === `effect/${member.module}`) && isSelected(member, selector);
    },
    uses: (sourceCode: SourceCode, selector: Selector): readonly ESTree.Node[] =>
        Object.entries(selector).flatMap(([module, names]) => {
            const held = index(sourceCode).modules.get(module);
            return held === undefined ? [] : (names instanceof RegExp ? [...held.keys()].filter((name) => names.test(name)) : names).flatMap((name) => held.get(name) ?? []);
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Members, type Selector };
