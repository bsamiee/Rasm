import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly module: string; readonly name: string; readonly source: string };
type Selector = Readonly<Record<string, readonly string[] | RegExp>>;
type Guard = { readonly node: ESTree.CallExpression; readonly member: Member; readonly subject: ESTree.Node; readonly field: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const FAMILY = /^(?:effect|@effect\/[^/]+)(?:\/|$)/u;
const MODULE = /^[A-Z]/u;
const CARRIERS = new Set(['Cache', 'Channel', 'Deferred', 'Effect', 'Fiber', 'FiberHandle', 'FiberMap', 'FiberSet', 'Layer', 'Pool', 'PubSub', 'Queue', 'RcMap', 'Ref', 'Request', 'RequestResolver', 'Resource', 'Schedule', 'ScopedCache', 'Sink', 'Stream', 'SubscriptionRef', 'SynchronizedRef', 'TxRef']);
const GUARDS: ReadonlyMap<string, ReadonlyMap<string, string>> = new Map([
    [
        'Option',
        new Map([
            ['isSome', 'value'],
            ['isNone', 'value'],
        ]),
    ],
    [
        'Result',
        new Map([
            ['isSuccess', 'success'],
            ['isFailure', 'failure'],
        ]),
    ],
    [
        'Exit',
        new Map([
            ['isSuccess', 'value'],
            ['isFailure', 'cause'],
        ]),
    ],
]);
const indexes = new WeakMap<ESTree.Program, ReadonlyMap<ESTree.Node, Member>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (source: string, module: string, node: ESTree.Node): readonly [ESTree.Node, Member] => {
    const { parent } = node;
    const isOwner = (parent?.type === 'TSQualifiedName' && parent.left === node) || (parent?.type === 'MemberExpression' && parent.object === node);
    const name = isOwner ? Nodes.key(parent) : undefined;
    const direct = isOwner && name !== undefined ? ([parent, { module, name, source }] as const) : ([node, { module, name: '', source }] as const);
    return isOwner && name !== undefined && module === '' && MODULE.test(name) ? read(source, name, parent) : direct;
};

const index = ({ ast, getDeclaredVariables }: SourceCode): ReadonlyMap<ESTree.Node, Member> =>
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
                                : references.map(({ identifier }): readonly [ESTree.Node, Member] => {
                                      const direct: readonly [ESTree.Node, Member] = name === undefined ? read(source, module, identifier) : [identifier, { module: owner, name, source }];
                                      return name !== undefined && module === '' && MODULE.test(name) ? read(source, name, identifier) : direct;
                                  });
                        });
                    }),
            ),
    );

const isSelected = (member: Member | undefined, selector: Selector): boolean => {
    const names = member === undefined ? undefined : selector[member.module];
    return member !== undefined && names !== undefined && (names instanceof RegExp ? names.test(member.name) : names.includes(member.name));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Members = {
    of: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Member | undefined => (node === null || node === undefined ? undefined : index(sourceCode).get(node)),
    carrier: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Member | undefined => {
        const member = Members.of(sourceCode, node);
        return member !== undefined && CARRIERS.has(member.module) ? member : undefined;
    },
    imported: (sourceCode: SourceCode): boolean => index(sourceCode).size > 0,
    is: (sourceCode: SourceCode, node: ESTree.Node | null | undefined, selector: Selector): boolean => isSelected(Members.of(sourceCode, node), selector),
    uses: (sourceCode: SourceCode, selector: Selector): readonly ESTree.Node[] =>
        index(sourceCode)
            .entries()
            .filter(([, member]) => isSelected(member, selector))
            .map(([node]) => node)
            .toArray(),
    guards: (sourceCode: SourceCode): readonly Guard[] =>
        index(sourceCode)
            .entries()
            .flatMap(([node, member]): readonly Guard[] => {
                const field = GUARDS.get(member.module)?.get(member.name);
                const call = Nodes.call(node);
                const subject = call?.arguments[0];
                return field === undefined || call === undefined || subject === undefined || subject.type === 'SpreadElement' ? [] : [{ node: call, member, subject, field }];
            })
            .toArray(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Members };
