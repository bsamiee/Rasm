import type { ESTree, Variable } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly key?: string; readonly node: ESTree.Node; readonly value: ESTree.Node; readonly accessor?: true };
type Exported = { readonly name: string; readonly node: ESTree.Node; readonly declared: ESTree.Node; readonly binding?: Variable; readonly typeOnly: boolean };
type Fields = readonly (Member | null)[];

class Exports {
    static readonly #held = new WeakMap<Program, Exports>();
    static readonly of = (program: Program): Exports => Exports.#held.getOrInsertComputed(program, () => new Exports(program));

    readonly #program: Program;
    #list?: readonly Exported[];
    #members?: readonly Member[];
    #values?: ReadonlySet<ESTree.Node>;

    constructor(program: Program) {
        this.#program = program;
    }

    get list(): readonly Exported[] {
        this.#list ??= this.#program.source.ast.body.flatMap((statement) => exported(this.#program, statement));
        return this.#list;
    }

    get members(): readonly Member[] {
        this.#members ??= Map.groupBy(
            this.list.flatMap(({ declared, typeOnly }) => (typeOnly ? [] : members(this.#program, declared))),
            ({ node }) => node,
        )
            .values()
            .flatMap((group) => (group.length === 1 ? group : new Map(group.map((member) => [member.key, member])).values()))
            .toArray();
        return this.#members;
    }

    get values(): ReadonlySet<ESTree.Node> {
        this.#values ??= new Set(this.members.map(({ value }) => value));
        return this.#values;
    }

    has(declaration: Site): boolean {
        return this.list.some(({ declared, binding }) => declared === declaration || binding?.defs.some(({ node }) => node === declaration) === true);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isType = Nodes.is('TSInterfaceDeclaration', 'TSTypeAliasDeclaration');

const exported = (program: Program, statement: ESTree.Statement): readonly Exported[] =>
    Nodes.match<readonly Exported[]>(statement, {
        ExportDefaultDeclaration: (node) => {
            const binding = program.variable(Nodes.unwrap(node.declaration));
            const declared = program.definition(binding)?.node ?? node.declaration;
            return [{ name: 'default', node, declared, ...(binding !== undefined && { binding }), typeOnly: isType(declared) }];
        },
        ExportNamedDeclaration: ({ source, specifiers, declaration, exportKind }) =>
            source === null
                ? [
                      ...specifiers.flatMap((node) => {
                          const binding = program.variable(node.local);
                          const definition = program.definition(binding);
                          return binding === undefined || definition === undefined || definition.type === 'ImportBinding' ? [] : [{ name: Nodes.name(node.exported), node, declared: definition.node, binding, typeOnly: exportKind === 'type' || node.exportKind === 'type' || isType(definition.node) }];
                      }),
                      ...(declaration === null ? [] : program.source.getDeclaredVariables(declaration)).flatMap((binding) => {
                          const definition = binding.defs.find(({ type, node, parent }) => type !== 'Parameter' && (node === declaration || (type === 'Variable' && parent === declaration)));
                          return definition === undefined ? [] : [{ name: binding.name, node: definition.name, declared: definition.node, binding, typeOnly: isType(definition.node) }];
                      }),
                  ]
                : [],
    }) ?? [];

const copies = (program: Program, method: string, inputs: readonly ESTree.Node[], seen: ReadonlySet<ESTree.Node>, mode: 'own' | 'copy'): Fields | undefined => {
    const [held, ...rest] = inputs;
    const target = program.origin(held, 'unescaped');
    const isPlain = Nodes.isCallable(target) || Nodes.as(target, 'ObjectExpression')?.properties.every((property) => property.type === 'Property' && property.kind === 'init' && ![undefined, '__proto__'].includes(program.key(property))) === true;
    const pairs = method === 'fromEntries' && target?.type === 'ArrayExpression' ? target.elements : undefined;
    const joined = method === 'assign' && isPlain ? inputs.flatMap((input) => fields(program, input, seen, 'copy')) : undefined;
    const single = method === 'freeze' && held !== undefined ? fields(program, held, seen, mode) : undefined;
    const listed = pairs?.map((entry) => {
        const pair = Nodes.as(program.origin(entry, 'unescaped'), 'ArrayExpression');
        const [key, value, ...others] = pair?.elements ?? [];
        const known = program.value(key);
        return pair === undefined || known === undefined || value === null || value === undefined || value.type === 'SpreadElement' || others.length > 0 ? null : { key: String(known.value), node: pair, value };
    });
    return joined ?? (rest.length === 0 ? (single ?? listed) : undefined);
};

const fields = (program: Program, input: ESTree.Node, parents: ReadonlySet<ESTree.Node>, mode: 'own' | 'copy' = 'own'): Fields => {
    const node = program.origin(input, 'unescaped');
    const seen = new Set([...parents, ...(node === undefined ? [] : [node])]);
    const read = Nodes.match<Fields | undefined>(node === undefined || parents.has(node) ? undefined : node, {
        ObjectExpression: ({ properties }) =>
            properties.flatMap((property) => {
                const key = program.key(property);
                const held = Nodes.as(property, 'Property');
                const getter = held?.kind === 'get' ? Nodes.returned(held.value) : undefined;
                const member = { node: property, value: getter ?? (held?.kind === 'init' ? held.value : property), ...(getter !== undefined && mode === 'own' && { accessor: true as const }) };
                const own = key === undefined ? [null] : [{ key, ...member }];
                return property.type === 'SpreadElement' ? fields(program, property.argument, seen, 'copy') : own.slice(Number(Nodes.isPrototype(property)));
            }),
        CallExpression: ({ callee, arguments: inputs, optional }) => (callee.type === 'MemberExpression' && !optional && !callee.optional && program.isGlobal(callee.object, 'Object') ? copies(program, Nodes.key(callee) ?? '', inputs, seen, mode) : undefined),
        Identifier: (name) => (program.definition(name)?.node.type === 'ImportNamespaceSpecifier' ? [null, { node: input, value: input }] : undefined),
    });
    return read ?? [null];
};

const members = (program: Program, input: Site, parents: ReadonlySet<ESTree.Node> = new Set()): readonly Member[] => {
    const origin = program.origin(input, 'unescaped');
    const node = origin === undefined || parents.has(origin) ? undefined : origin;
    const nested = (value: Site) => members(program, value, new Set([...parents, ...(node === undefined ? [] : [node])]));
    const assembled = (held: ESTree.Node): readonly Member[] => {
        const found = fields(program, held, parents);
        const last = found.slice(found.lastIndexOf(null) + 1).filter((member) => member?.key !== undefined);
        return [...found.filter((member) => member !== null && member.key === undefined), ...new Map(last.map((member) => [member?.key, member])).values()].filter((member) => member !== null);
    };
    const own = Nodes.isClass(node)
        ? node.body.body.flatMap((element) => {
              const value = Nodes.match<Site>(element, { PropertyDefinition: (field) => field.value, MethodDefinition: ({ kind, value: method }) => (kind === 'get' ? Nodes.returned(method) : undefined) });
              const key = program.key(element);
              return value !== undefined && value !== null && key !== undefined && Nodes.isPublic(element) ? [{ key, node: element, value }] : [];
          })
        : Nodes.match<readonly Member[]>(node, {
              TSModuleDeclaration: ({ declare, body, parent }) =>
                  (declare ? [] : (body?.body ?? [])).flatMap((statement) => exported(program, statement).flatMap(({ name, declared, typeOnly }) => (!typeOnly && declared.type === 'VariableDeclarator' && declared.init !== null ? [{ key: name, node: parent, value: declared.init }] : []))),
              ObjectExpression: assembled,
              CallExpression: assembled,
          });
    const held = Nodes.match<readonly Site[]>(node, { VariableDeclarator: ({ init }) => [init], ArrayExpression: ({ elements }) => elements.map((element) => (element?.type === 'SpreadElement' ? element.argument : element)) });
    return [...(held ?? []).flatMap(nested), ...(own ?? []).flatMap((member) => [member, ...(member.key === undefined ? [] : nested(member.value))])];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Exports };
