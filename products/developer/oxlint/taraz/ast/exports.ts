import type { ESTree, SourceCode, Variable } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [VALUES] --------------------------------------------------------------------------

const listCache = new WeakMap<ESTree.Program, readonly Exported[]>();
const memberCache = new WeakMap<ESTree.Program, readonly Member[]>();
const memberValueCache = new WeakMap<ESTree.Program, ReadonlySet<ESTree.Node>>();

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly key?: string; readonly node: ESTree.Node; readonly value: ESTree.Node; readonly accessor?: true };
type Exported = { readonly name: string; readonly node: ESTree.Node; readonly declared?: ESTree.Node; readonly binding?: Variable; readonly typeOnly: boolean };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isType = Nodes.is('TSInterfaceDeclaration', 'TSTypeAliasDeclaration');

const isPublic = (node: ESTree.Node): boolean => (!('accessibility' in node) || (node.accessibility !== 'private' && node.accessibility !== 'protected')) && (!('key' in node) || node.key.type !== 'PrivateIdentifier');

const fields = (sourceCode: SourceCode, input: ESTree.Node, parents: ReadonlySet<ESTree.Node>, mode: 'own' | 'copy' = 'own'): readonly (Member | null)[] => {
    const node = Scopes.origin(sourceCode, input, 'unescaped');
    const next = node === undefined ? parents : new Set([...parents, node]);
    const copied = (source: ESTree.Node) => fields(sourceCode, source, next, 'copy');
    const isPlain = (target: ESTree.Node | undefined): boolean => target?.type === 'ObjectExpression' && target.properties.every((property) => property.type === 'Property' && property.kind === 'init' && ![undefined, '__proto__'].includes(Scopes.key(sourceCode, property)));
    const builders: Partial<Record<string, (inputs: readonly ESTree.Node[]) => readonly (Member | null)[] | undefined>> = {
        assign: (inputs) => {
            const target = Scopes.origin(sourceCode, inputs[0], 'unescaped');
            return isPlain(target) || Nodes.isCallable(target) ? inputs.flatMap(copied) : undefined;
        },
        freeze: ([held, ...rest]) => (held === undefined || rest.length > 0 ? undefined : fields(sourceCode, held, next, mode)),
        fromEntries: ([held, ...rest]) => {
            const rows = rest.length === 0 ? Scopes.origin(sourceCode, held, 'unescaped') : undefined;
            return rows?.type === 'ArrayExpression'
                ? rows.elements.map((entry): Member | null => {
                      const pair = Scopes.origin(sourceCode, entry, 'unescaped');
                      const [key, value] = pair?.type === 'ArrayExpression' && pair.elements.length === 2 ? pair.elements : [];
                      const known = Scopes.value(sourceCode, key);
                      return pair !== undefined && known !== undefined && value !== null && value !== undefined && value.type !== 'SpreadElement' ? { key: String(known.value), node: pair, value } : null;
                  })
                : undefined;
        },
    };
    const read =
        node === undefined || parents.has(node)
            ? undefined
            : Nodes.match<readonly (Member | null)[] | undefined>(node, {
                  ObjectExpression: ({ properties }) =>
                      properties.flatMap((property) => {
                          const key = Scopes.key(sourceCode, property);
                          const getter = property.type === 'Property' && property.kind === 'get' ? Nodes.returned(property.value) : undefined;
                          const value = getter ?? (property.type === 'Property' && property.kind === 'init' ? property.value : property);
                          const isPrototype = property.type === 'Property' && !property.computed && !property.shorthand && !property.method && property.kind === 'init' && key === '__proto__';
                          const member: Member | null = key === undefined ? null : { key, node: property, value, ...(getter !== undefined && mode === 'own' && { accessor: true }) };
                          const own = isPrototype ? [] : [member];
                          return property.type === 'SpreadElement' ? copied(property.argument) : own;
                      }),
                  CallExpression: ({ callee, arguments: inputs, optional }) => (callee.type === 'MemberExpression' && !optional && !callee.optional && Scopes.isGlobal(sourceCode, callee.object, 'Object') ? builders[Nodes.key(callee) ?? '']?.(inputs) : undefined),
                  Identifier: (name) => (Scopes.definition(Scopes.resolve(sourceCode, name))?.node.type === 'ImportNamespaceSpecifier' ? [null, { node: input, value: input }] : undefined),
              });
    return read ?? [null];
};

const EXPORT_READERS: Partial<Record<ESTree.Statement['type'], (sourceCode: SourceCode, statement: ESTree.Statement) => readonly Exported[]>> = {
    ExportDefaultDeclaration: (sourceCode, statement) => {
        const expression = statement.type === 'ExportDefaultDeclaration' ? statement.declaration : undefined;
        const binding = expression === undefined ? undefined : Scopes.resolve(sourceCode, Nodes.unwrap(expression));
        const declared = Scopes.definition(binding)?.node ?? expression;
        return declared === undefined ? [] : [{ name: 'default', node: statement, declared, ...(binding !== undefined && { binding }), typeOnly: isType(declared) }];
    },
    ExportNamedDeclaration: (sourceCode, statement) =>
        statement.type === 'ExportNamedDeclaration' && statement.source === null
            ? [
                  ...statement.specifiers.flatMap((specifier) => {
                      const binding = Scopes.resolve(sourceCode, specifier.local);
                      const local = Scopes.definition(binding);
                      return binding === undefined || local === undefined || local.type === 'ImportBinding' ? [] : [{ name: Exports.name(specifier.exported), node: specifier, declared: local.node, binding, typeOnly: statement.exportKind === 'type' || specifier.exportKind === 'type' || isType(local.node) }];
                  }),
                  ...(statement.declaration === null ? [] : sourceCode.getDeclaredVariables(statement.declaration)).flatMap((binding) => {
                      const definition = binding.defs.find(({ type, node, parent }) => type !== 'Parameter' && (node === statement.declaration || (type === 'Variable' && parent === statement.declaration)));
                      return definition === undefined ? [] : [{ name: binding.name, node: definition.name, declared: definition.node, binding, typeOnly: isType(definition.node) }];
                  }),
              ]
            : [],
};

const members = (sourceCode: SourceCode, input: ESTree.Node | null | undefined, parents: ReadonlySet<ESTree.Node>): readonly Member[] => {
    const origin = Scopes.origin(sourceCode, input, 'unescaped');
    const node = origin === undefined || parents.has(origin) ? undefined : origin;
    const next = node === undefined ? parents : new Set([...parents, node]);
    const nested = (value: ESTree.Node | null | undefined) => members(sourceCode, value, next);
    const namespace = node?.type === 'TSModuleDeclaration' && !node.declare ? node : undefined;
    const candidates = node?.type === 'ObjectExpression' || node?.type === 'CallExpression' ? fields(sourceCode, node, parents) : undefined;
    const own = Nodes.isClass(node)
        ? node.body.body.flatMap((element) => {
              const value = Nodes.match(element, { PropertyDefinition: ({ value: held }) => held ?? undefined, MethodDefinition: ({ kind, value: method }) => (kind === 'get' ? Nodes.returned(method) : undefined) });
              const key = Scopes.key(sourceCode, element);
              return value !== undefined && key !== undefined && isPublic(element) ? [{ key, node: element, value }] : [];
          })
        : (namespace?.body?.body.flatMap((statement) => EXPORT_READERS[statement.type]?.(sourceCode, statement).flatMap(({ name, declared, typeOnly }) => (!typeOnly && declared?.type === 'VariableDeclarator' && declared.init !== null ? [{ key: name, node: namespace.parent, value: declared.init }] : [])) ?? []) ??
          (candidates === undefined ? [] : [...candidates.flatMap((member) => (member !== null && member.key === undefined ? [member] : [])), ...new Map(candidates.slice(candidates.lastIndexOf(null) + 1).flatMap((member) => (member?.key === undefined ? [] : [[member.key, member] as const]))).values()]));
    return [
        ...(node?.type === 'VariableDeclarator' ? nested(node.init) : []),
        ...(node?.type === 'ArrayExpression' ? node.elements.flatMap((element) => nested(element?.type === 'SpreadElement' ? element.argument : element)) : []),
        ...own.flatMap((member) => [member, ...(member.key === undefined ? [] : nested(member.value))]),
    ];
};

const Exports = {
    name: (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name),
    isPublic,
    list: (sourceCode: SourceCode): readonly Exported[] => listCache.getOrInsertComputed(sourceCode.ast, ({ body }) => body.flatMap((statement) => EXPORT_READERS[statement.type]?.(sourceCode, statement) ?? [])),
    has: (sourceCode: SourceCode, declaration: ESTree.Node): boolean => Exports.list(sourceCode).some(({ declared, binding }) => declared === declaration || binding?.defs.some(({ node }) => node === declaration) === true),
    members: (sourceCode: SourceCode): readonly Member[] =>
        memberCache.getOrInsertComputed(sourceCode.ast, () =>
            Map.groupBy(
                Exports.list(sourceCode)
                    .values()
                    .flatMap(({ declared, typeOnly }) => (typeOnly ? [] : members(sourceCode, declared, new Set()))),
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
