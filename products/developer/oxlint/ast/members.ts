import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FAMILY = /^(?:effect|@effect\/[^/]+)(?:\/|$)/u;
const MODULE = /^[A-Z]/u;
const CARRIERS = new Set(['Cache', 'Channel', 'Deferred', 'Effect', 'Fiber', 'FiberHandle', 'FiberMap', 'FiberSet', 'Layer', 'Pool', 'PubSub', 'Queue', 'RcMap', 'Ref', 'Request', 'RequestResolver', 'Resource', 'Schedule', 'ScopedCache', 'Sink', 'Stream', 'SubscriptionRef', 'SynchronizedRef', 'TxRef']);
const indexes = new WeakMap<ESTree.Program, ReadonlyMap<ESTree.Node, { readonly module: string; readonly name: string }>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (module: string, node: ESTree.Node): readonly [ESTree.Node, { readonly module: string; readonly name: string }] => {
    const { parent } = node;
    const isOwner = (parent?.type === 'TSQualifiedName' && parent.left === node) || (parent?.type === 'MemberExpression' && parent.object === node);
    const name = isOwner ? Nodes.key(parent) : undefined;
    const direct = isOwner && name !== undefined ? ([parent, { module, name }] as const) : ([node, { module, name: '' }] as const);
    return isOwner && name !== undefined && module === '' && MODULE.test(name) ? read(name, parent) : direct;
};

const index = ({ ast, getDeclaredVariables }: SourceCode): ReadonlyMap<ESTree.Node, { readonly module: string; readonly name: string }> =>
    indexes.getOrInsertComputed(
        ast,
        ({ body }) =>
            new Map(
                body
                    .filter((statement) => statement.type === 'ImportDeclaration')
                    .filter(({ importKind, source }) => importKind !== 'type' && FAMILY.test(source.value))
                    .flatMap((declaration) => {
                        const source = declaration.source.value;
                        const file = source.slice(source.lastIndexOf('/') + 1);
                        const module = MODULE.test(file) ? file : '';
                        const owner = source === 'effect' ? 'Function' : module;
                        return getDeclaredVariables(declaration).flatMap(({ defs: [definition], references }) => {
                            const specifier = definition?.node.type === 'ImportSpecifier' ? definition.node : undefined;
                            const literalName = specifier?.imported.type === 'Literal' ? specifier.imported.value : undefined;
                            const name = specifier?.imported.type === 'Identifier' ? specifier.imported.name : literalName;
                            return definition === undefined || specifier?.importKind === 'type'
                                ? []
                                : references.map(({ identifier }): readonly [ESTree.Node, { readonly module: string; readonly name: string }] => {
                                      const direct: readonly [ESTree.Node, { readonly module: string; readonly name: string }] = name === undefined ? read(module, identifier) : [identifier, { module: owner, name }];
                                      return name !== undefined && module === '' && MODULE.test(name) ? read(name, identifier) : direct;
                                  });
                        });
                    }),
            ),
    );

const isSelected = (member: { readonly module: string; readonly name: string } | undefined, selector: Record<string, readonly string[] | RegExp>): boolean => {
    const names = member === undefined ? undefined : selector[member.module];
    return member !== undefined && names !== undefined && (names instanceof RegExp ? names.test(member.name) : names.includes(member.name));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Members = {
    of: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): { readonly module: string; readonly name: string } | undefined => (node === null || node === undefined ? undefined : index(sourceCode).get(node)),
    carrier: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): { readonly module: string; readonly name: string } | undefined => {
        const member = Members.of(sourceCode, node);
        return member !== undefined && CARRIERS.has(member.module) ? member : undefined;
    },
    imported: (sourceCode: SourceCode): boolean => index(sourceCode).size > 0,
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
