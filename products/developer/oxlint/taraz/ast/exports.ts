import type { ESTree, Variable } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly key?: string | undefined; readonly node: ESTree.Node; readonly value: ESTree.Node; readonly isAccessor: boolean };
type Exported = { readonly name: string; readonly node: ESTree.Node; readonly declared: ESTree.Node; readonly binding?: Variable; readonly typeOnly: boolean };

class Exports {
    static readonly #models = new WeakMap<Program, Exports>();
    static readonly of = (program: Program): Exports => Exports.#models.getOrInsertComputed(program, () => new Exports(program));

    readonly list: readonly Exported[];
    readonly #program: Program;
    #members?: readonly Member[];
    #values?: ReadonlySet<ESTree.Node>;

    constructor(program: Program) {
        this.#program = program;
        this.list = program.source.ast.body.flatMap((statement) => exported(program, statement));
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

    has(declaration: Node): boolean {
        return this.list.some(({ declared, binding }) => declared === declaration || binding?.defs.some(({ node }) => node === declaration) === true);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const exported = (program: Program, statement: ESTree.Statement): readonly Exported[] => {
    const isType = Node.is('TSInterfaceDeclaration', 'TSTypeAliasDeclaration');
    const row = (name: string, node: ESTree.Node, declared: ESTree.Node, binding: Variable | undefined, typeOnly = false): Exported => ({ name, node, declared, ...(binding !== undefined && { binding }), typeOnly: typeOnly || isType(declared) });
    return (
        Node.match<readonly Exported[]>(statement, {
            ExportDefaultDeclaration: (node) => {
                const binding = program.variable(Node.unwrap(node.declaration));
                return [row('default', node, program.definition(binding)?.node ?? node.declaration, binding)];
            },
            ExportNamedDeclaration: ({ source, specifiers, declaration, exportKind }) => [
                ...(source === null ? specifiers : []).flatMap((node) => {
                    const { type, node: declared } = program.definition(node.local) ?? {};
                    return declared === undefined || type === 'ImportBinding' ? [] : [row(Node.name(node.exported), node, declared, program.variable(node.local), exportKind === 'type' || node.exportKind === 'type')];
                }),
                ...(declaration === null ? [] : program.source.getDeclaredVariables(declaration)).flatMap((binding) => {
                    const definition = binding.defs.find(({ type, node, parent }) => type !== 'Parameter' && (node === declaration || (type === 'Variable' && parent === declaration)));
                    return definition === undefined ? [] : [row(binding.name, definition.name, definition.node, binding)];
                }),
            ],
        }) ?? []
    );
};

const members = (program: Program, input: Node): readonly Member[] =>
    Node.acyclic<readonly Member[]>([], (given, again) => {
        const node = program.origin(given, 'unescaped');
        const assembled = (): readonly Member[] => {
            const fields = program
                .fields(node)
                .filter((field) => field === undefined || field.key !== undefined || field.value !== undefined)
                .map((field) => field && { ...field, value: field.value ?? field.node });
            const known = fields.slice(fields.lastIndexOf(undefined) + 1).filter((field) => field?.key !== undefined);
            return [...fields.filter((field) => field?.key === undefined), ...new Map(known.map((field) => [field?.key, field])).values()].filter((field) => field !== undefined);
        };
        const own = Node.isClass(node)
            ? node.body.body.flatMap((element) => {
                  const value = Node.match<Node>(element, { PropertyDefinition: (field) => field.value, MethodDefinition: ({ kind, value: method }) => (kind === 'get' ? Node.returned(method) : undefined) });
                  const key = program.key(element);
                  return value !== undefined && value !== null && key !== undefined && Node.isPublic(element) ? [{ key, node: element, value, isAccessor: false }] : [];
              })
            : Node.match<readonly Member[]>(node, {
                  TSModuleDeclaration: ({ declare, body, parent }) =>
                      (declare ? [] : (body?.body ?? [])).flatMap((statement) => exported(program, statement).flatMap(({ name, declared, typeOnly }) => (!typeOnly && declared.type === 'VariableDeclarator' && declared.init !== null ? [{ key: name, node: parent, value: declared.init, isAccessor: false }] : []))),
                  ObjectExpression: assembled,
                  CallExpression: assembled,
              });
        const parts = Node.match<readonly Node[]>(node, { VariableDeclarator: ({ init }) => [init], ArrayExpression: ({ elements }) => elements.map((element) => (element?.type === 'SpreadElement' ? element.argument : element)) });
        return [...(parts ?? []).flatMap((part) => again(part)), ...(own ?? []).flatMap((member) => [member, ...(member.key === undefined ? [] : again(member.value))])];
    })(input);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Exports };
