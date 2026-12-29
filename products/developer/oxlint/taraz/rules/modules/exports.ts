import type { ESTree, Variable } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Exports } from '#/ast/exports';
import { Node } from '#/ast/node';
import { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEMBERS]

const fieldOf = (owner: Node, name: string | undefined, isStatic: boolean): ESTree.Node | undefined =>
    (Node.isClass(owner) ? owner.body.body : [])
        .values()
        .flatMap<ESTree.Node>((member) => (!isStatic && member.type === 'MethodDefinition' && member.kind === 'constructor' ? member.value.params : [member]))
        .find((member) => {
            const parameter = Node.as(member, 'TSParameterProperty')?.parameter;
            const binding = Node.as(parameter?.type === 'AssignmentPattern' ? parameter.left : parameter, 'Identifier');
            return name !== undefined && (('static' in member && member.static === isStatic && Node.key(member) === name) || binding?.name === name);
        });

const isCopied = (owner: ESTree.Node, method: ESTree.Node, key: string): boolean => Node.isClass(owner) && owner.body.body.some((member) => member !== method && 'static' in member && member.static && Node.key(member) === key);

const forwardsArguments = (program: Program, { params }: ESTree.Function, inputs: readonly ESTree.Node[]): boolean =>
    inputs.length === params.length &&
    inputs.every((argument, position) => {
        const parameter = params[position];
        return parameter?.type === 'Identifier' && !program.children(parameter).some(Node.is('Decorator')) && argument.type === 'Identifier' && parameter.name === argument.name;
    });

const isPlainMethod = (member: Node): member is ESTree.MethodDefinition => member?.type === 'MethodDefinition' && member.static && member.kind === 'method' && !member.value.async && !member.value.generator && Node.isPublic(member);

const hasField = (program: Program, owner: ESTree.Class, factory: ESTree.Function, field: string): boolean => {
    const result = factory.returnType?.typeAnnotation ?? Node.returnValue(factory);
    const instance = Node.match<ESTree.Node>(result, { TSTypeReference: ({ typeName }) => typeName, NewExpression: ({ callee }) => callee });
    const target = program.definition(instance)?.node === owner ? owner : undefined;
    const member = fieldOf(target, field, false);
    const shape = program.is(target?.superClass, { Data: ['Class'] }) ? Node.as(target?.superTypeArguments?.params[0], 'TSTypeLiteral') : undefined;
    const property = result?.type === 'ObjectExpression' ? program.property(result, field) : undefined;
    return (member !== undefined && Node.isPublic(member)) || shape?.members.some((part) => part.type === 'TSPropertySignature' && !part.computed && part.key.type === 'Identifier' && part.key.name === field) === true || (property !== undefined && property !== null);
};

// --- [LOCAL_VALUES]

const localValue = (program: Program, node: ESTree.Node, key: string | undefined, value: ESTree.Node): { readonly declarator: ESTree.VariableDeclarator; readonly isCallable: boolean; readonly fits: boolean } | undefined => {
    const variable = value.type === 'Identifier' ? program.variable(value) : undefined;
    const constant = variable !== undefined && Program.isModuleLevel(variable) && Node.sole(program.reads(variable)) === value ? Node.constant(program.definition(variable)?.node) : undefined;
    const declarator = constant?.id.type === 'Identifier' && Node.annotation(constant.id) === undefined && !Exports.of(program).has(constant) ? constant : undefined;
    const property = Node.as(node, 'Property');
    const next = property?.computed === false ? Node.closest(property, Node.is('VariableDeclarator')) : undefined;
    const object = Node.literal(next?.init);
    const statement = Node.as(next?.parent, 'VariableDeclaration');
    const declaration = Node.as(declarator?.parent, 'VariableDeclaration');
    const nextStatement = statement?.parent.type === 'ExportNamedDeclaration' ? statement.parent : statement;
    const isNext = Node.as(object, 'ObjectExpression')?.properties[0] === node && statement?.declarations[0] === next && declaration?.declarations.at(-1) === declarator && declaration !== undefined && program.source.getTokenAfter(declaration)?.range[0] === nextStatement?.range[0];
    const isCallable = declarator?.init !== null && declarator !== undefined && Node.isCallable(Node.unwrap(declarator.init));
    const isNamed = value.type === 'Identifier' && value.name === key;
    const isBeside = declarator !== undefined && next !== undefined && program.source.getScope(value) === program.source.getScope(declarator) && object === node.parent && Node.annotation(next.id) === undefined && (property?.shorthand !== true || key !== '__proto__');
    return declarator === undefined ? undefined : { declarator, isCallable: isCallable && isNamed, fits: isBeside && (isCallable ? isNamed : isNext) };
};

const isGathered = (program: Program, node: ESTree.Node): boolean => {
    const { properties = [] } = Node.owner(node, 'ObjectExpression', 'properties') ?? {};
    const isTaken = (property: ESTree.Node): boolean => {
        const value = Node.as(property, 'Property')?.value;
        const source = value && Node.unwrap(value);
        const definition = source?.type === 'Identifier' ? program.definition(source) : undefined;
        return definition?.type === 'ImportBinding' && definition.node.type !== 'ImportNamespaceSpecifier' && source?.type === 'Identifier' && source.name !== Node.key(property);
    };
    return properties.length > 1 && properties.every(isTaken);
};

const isPaired = (node: ESTree.Node, key: string | undefined): boolean => {
    const peers: readonly ESTree.Node[] = Node.owner(node, 'ClassBody', 'body')?.body ?? Node.owner(node, 'ObjectExpression', 'properties')?.properties ?? [];
    return peers.some((peer) => 'kind' in peer && peer.kind === 'set' && Node.key(peer) === key && (!('static' in peer) || !('static' in node) || peer.static === node.static));
};

const isOwnField = (program: Program, node: ESTree.Node, receiver: ESTree.Node, isAccessor: boolean): boolean => {
    const name = receiver.type === 'MemberExpression' && receiver.object.type === 'ThisExpression' && !receiver.optional ? Node.key(receiver) : undefined;
    const field = node.type === 'MethodDefinition' ? fieldOf(node.parent.parent, name, node.static) : undefined;
    const property = isAccessor && name !== undefined ? program.property(Node.owner(node, 'ObjectExpression', 'properties'), name) : undefined;
    return (field !== undefined && Node.isPublic(field)) || (property !== undefined && property !== null);
};

// --- [CONCEPTS]

const partsOf = (program: Program, binding: Variable, parts: ReadonlySet<Variable> = new Set()): ReadonlySet<Variable> =>
    parts.has(binding) || !Program.isModuleLevel(binding)
        ? parts
        : binding.defs
              .flatMap(({ node }) => program.references(node))
              .flatMap(({ resolved }) => resolved ?? [])
              .reduce<ReadonlySet<Variable>>((visited, variable) => partsOf(program, variable, visited), new Set([...parts, binding]));

// --- [COMPOSITION] ---------------------------------------------------------------------

const exports = defineRules(import.meta.url, {
    'no-forwarded-member': {
        type: 'suggestion',
        description: 'Report an exported member or accessor that forwards a value its owner or importer already holds',
        messages: {
            imported: 'Readers import `{{value}}` from the module declaring it, remove member `{{key}}`',
            namespace: 'Readers import `{{value}}` from its module, remove the namespace copy',
            forwarded: 'Readers take `{{value}}` from its owner, remove member `{{key}}`',
            local: { fix: '`{{value}}` is read by member `{{key}}` alone, declare its value there' },
        },
        check: {
            MethodDefinition: (node, program) => {
                const isWritten = isPlainMethod(node) && !node.computed && node.override !== true && node.decorators.length === 0;
                const returnValue = isWritten ? Node.returnValue(node.value) : undefined;
                const outer = Node.as(returnValue, 'CallExpression');
                const projection = Node.as(outer?.callee ?? returnValue, 'MemberExpression');
                const call = projection?.computed === false && !projection.optional ? Node.as(projection.object, 'CallExpression') : undefined;
                const create = Node.as(call?.callee, 'MemberExpression');
                const owner = Node.as(node.parent.parent, 'ClassDeclaration');
                const isOwn = owner !== undefined && create?.computed === false && !create.optional && program.definition(create.object)?.node === owner && Exports.of(program).has(owner);
                const key = Node.key(node);
                const field = Node.key(projection);
                const factory = isOwn && Node.key(create) !== key ? fieldOf(owner, Node.key(create), true) : undefined;
                return (
                    returnValue !== undefined &&
                    owner !== undefined &&
                    key !== undefined &&
                    field !== undefined &&
                    isPlainMethod(factory) &&
                    forwardsArguments(program, node.value, [...(call?.arguments ?? []), ...(outer?.arguments ?? [])]) &&
                    hasField(program, owner, factory.value, field) &&
                    !isCopied(owner, node, key) && { node, messageId: 'forwarded', data: { key, value: program.source.getText(returnValue) } }
                );
            },
            Program: (_, program) =>
                Exports.of(program).members.map(({ key, node, value, isAccessor }) => {
                    const source = Node.unwrap(value);
                    const projection = source.type === 'MemberExpression' && !source.optional ? source : undefined;
                    const receiver = projection?.object ?? source;
                    const variable = program.variable(receiver);
                    const definition = variable !== undefined && Program.isModuleLevel(variable) ? program.definition(variable) : undefined;
                    const isImported = definition?.type === 'ImportBinding';
                    const isNamespace = program.definition(variable)?.node.type === 'ImportNamespaceSpecifier';
                    const projectedKey = Node.key(projection);
                    const owner = Node.as(definition?.node, 'VariableDeclarator')?.init ?? definition?.node;
                    const ownerValue = owner && Node.unwrap(owner);
                    const hidden = Node.isClass(ownerValue) ? fieldOf(ownerValue, projectedKey, true) : undefined;
                    const isExported = definition !== undefined && !Node.contains(definition.node, node) && Exports.of(program).list.some((entry) => !entry.typeOnly && entry.definition === definition.node) && (hidden === undefined || Node.isPublic(hidden));
                    const local = localValue(program, node, key, value);
                    const isField = node.type === 'PropertyDefinition' && node.static && local?.isCallable === true;
                    const kinds = [
                        ['namespace', key === undefined || (source.type === 'Identifier' && isNamespace)],
                        ['forwarded', projectedKey !== undefined && !isPaired(node, key) && ((isImported && (isNamespace || key === projectedKey)) || isExported || isOwnField(program, node, receiver, isAccessor))],
                        ['imported', source.type === 'Identifier' && isImported && !isGathered(program, node)],
                        ['local', local?.fits === true || isField],
                    ] as const;
                    const [messageId] = kinds.find(([, isFound]) => isFound) ?? [];
                    return messageId !== undefined && { node, messageId, data: { key: key ?? '', value: program.source.getText(value) }, to: local?.fits === true ? Edits.inline(program, local.declarator, value) : undefined };
                }),
        },
    },
    'no-second-export': {
        type: 'suggestion',
        description: 'Report a module that exports a second concept',
        messages: { second: 'This module exports `{{main}}` already, and a reader should need one name. Make `{{name}}` part of it, or give its concept a module of its own' },
        check: {
            Program: (_, program) => {
                const names = new Map(Exports.of(program).list.map((entry) => [entry.name, entry]));
                const entries = names.has('default') ? [] : [...names.values()].flatMap(({ name, node, typeOnly, binding }) => (binding === undefined ? [] : [{ name, node, typeOnly, binding, parts: names.size > 1 ? partsOf(program, binding) : new Set() }]));
                const values = entries.filter(({ typeOnly }) => !typeOnly);
                const [main] = (values.length > 0 ? values : entries).toSorted((left, right) => right.parts.size - left.parts.size);
                return entries.map(({ name, node, typeOnly, binding, parts }) => main !== undefined && name !== main.name && !(typeOnly && (main.parts.has(binding) || parts.has(main.binding))) && { node, messageId: 'second', data: { main: main.name, name } });
            },
        },
    },
    'no-reexport': {
        type: 'suggestion',
        description: 'Report a second path to a name declared in another module',
        messages: { reexport: 'Readers import from the module declaring the name, remove the second path to it' },
        check: {
            ExportAllDeclaration: (node) => node.parent.type === 'Program' && { node, messageId: 'reexport' },
            ExportNamedDeclaration: (node, program) => node.parent.type === 'Program' && (node.source !== null || node.specifiers.some(({ local }) => program.definition(local)?.type === 'ImportBinding')) && { node, messageId: 'reexport' },
            Program: (_, program) =>
                Exports.of(program).list.map(({ node, definition, binding, typeOnly }) => {
                    const isDefault = node.type === 'ExportDefaultDeclaration';
                    const constant = Node.constant(definition);
                    const isUnpacked = Node.as(Node.as(definition, 'VariableDeclarator')?.id, 'ObjectPattern')?.properties.some((property) => property.type === 'Property' && property.value === binding?.identifiers[0] && Node.key(property) !== undefined) === true;
                    const value = typeOnly ? undefined : program.origin(isDefault ? node.declaration : constant?.init);
                    const member = value?.type === 'MemberExpression' && !value.optional && Node.key(value) !== undefined ? value : undefined;
                    const { type, node: source } = program.definition(member === undefined ? value : program.origin(member.object)) ?? {};
                    const isNamespace = source?.type === 'ImportNamespaceSpecifier';
                    const isWhole = member === undefined && (isDefault ? isNamespace : constant?.id.type === 'Identifier');
                    const isPart = !isDefault && isNamespace && (member !== undefined || isUnpacked);
                    return type === 'ImportBinding' && (isWhole || isPart) && { node, messageId: 'reexport' };
                }),
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { exports };
