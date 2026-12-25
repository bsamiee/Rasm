import type { ESTree, Variable } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly key?: string | undefined; readonly node: ESTree.Node; readonly value: ESTree.Node; readonly isAccessor: boolean };
type Export = { readonly name: string; readonly node: ESTree.Node; readonly definition: ESTree.Node; readonly binding?: Variable; readonly typeOnly: boolean };

class Exports {
    static readonly #models = new WeakMap<Program, Exports>();
    static readonly of = (program: Program): Exports => Exports.#models.getOrInsertComputed(program, () => new Exports(program));

    readonly list: readonly Export[];
    readonly #program: Program;
    #members?: readonly Member[];
    #values?: ReadonlySet<ESTree.Node>;

    constructor(program: Program) {
        this.#program = program;
        this.list = program.source.ast.body.flatMap((statement) => exportsOf(program, statement));
    }

    get members(): readonly Member[] {
        this.#members ??= Map.groupBy(
            this.list.flatMap(({ definition, typeOnly }) => (typeOnly ? [] : members(this.#program, definition))),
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
        return this.list.some(({ definition, binding }) => definition === declaration || binding?.defs.some(({ node }) => node === declaration) === true);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const exportsOf = (program: Program, statement: ESTree.Statement): readonly Export[] => {
    const isType = Node.is('TSInterfaceDeclaration', 'TSTypeAliasDeclaration');
    const row = (name: string, node: ESTree.Node, definition: ESTree.Node, binding: Variable | undefined, typeOnly = false): Export => ({ name, node, definition, ...(binding !== undefined && { binding }), typeOnly: typeOnly || isType(definition) });
    return (
        Node.match<readonly Export[]>(statement, {
            ExportDefaultDeclaration: (node) => {
                const binding = program.variable(Node.unwrap(node.declaration));
                return [row('default', node, program.definition(binding)?.node ?? node.declaration, binding)];
            },
            ExportNamedDeclaration: ({ source, specifiers, declaration, exportKind }) => [
                ...(source === null ? specifiers : []).flatMap((node) => {
                    const { type, node: definition } = program.definition(node.local) ?? {};
                    return definition === undefined || type === 'ImportBinding' ? [] : [row(Node.name(node.exported), node, definition, program.variable(node.local), exportKind === 'type' || node.exportKind === 'type')];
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
    Node.acyclic<readonly Member[]>([], (expression, again) => {
        const node = program.origin(expression, 'unescaped');
        const objectMembers = (): readonly Member[] => {
            const fields = program
                .fields(node)
                .filter((field) => field === undefined || field.key !== undefined || field.value !== undefined)
                .map((field) => field && { ...field, value: field.value ?? field.node });
            const namedFields = fields.slice(fields.lastIndexOf(undefined) + 1).filter((field) => field?.key !== undefined);
            return [...fields.filter((field) => field?.key === undefined), ...new Map(namedFields.map((field) => [field?.key, field])).values()].filter((field) => field !== undefined);
        };
        const own = Node.isClass(node)
            ? node.body.body.flatMap((element) => {
                  const value = Node.match<Node>(element, { PropertyDefinition: (field) => field.value, MethodDefinition: ({ kind, value: method }) => (kind === 'get' ? Node.returnValue(method) : undefined) });
                  const key = program.key(element);
                  return value !== undefined && value !== null && key !== undefined && Node.isPublic(element) ? [{ key, node: element, value, isAccessor: false }] : [];
              })
            : Node.match<readonly Member[]>(node, {
                  TSModuleDeclaration: ({ declare, body, parent }) =>
                      (declare ? [] : (body?.body ?? [])).flatMap((statement) =>
                          exportsOf(program, statement).flatMap(({ name, definition, typeOnly }) => (!typeOnly && definition.type === 'VariableDeclarator' && definition.init !== null ? [{ key: name, node: parent, value: definition.init, isAccessor: false }] : [])),
                      ),
                  ObjectExpression: objectMembers,
                  CallExpression: objectMembers,
              });
        const parts = Node.match<readonly Node[]>(node, { VariableDeclarator: ({ init }) => [init], ArrayExpression: ({ elements }) => elements.map((element) => (element?.type === 'SpreadElement' ? element.argument : element)) });
        return [...(parts ?? []).flatMap((part) => again(part)), ...(own ?? []).flatMap((member) => [member, ...(member.key === undefined ? [] : again(member.value))])];
    })(input);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Exports };
