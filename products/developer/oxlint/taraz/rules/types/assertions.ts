import type { ESTree, Reference } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const SQL = /^(?:effect\/sql|@effect\/sql-[^\/]+)(?:\/|$)/v;
const CONSTRUCTORS = { SqlClient: ['Base'], Statement: ['Constructor'] } satisfies Selector;
const USING_CLIENT = new Set(['use', 'useSync']);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SQL_CLIENTS]

const isClient = (program: Program, node: Node): boolean => {
    const { module = '', name, source = '' } = program.member(node) ?? {};
    return module === name && module.endsWith('Client') && SQL.test(source);
};

const isClientType = (program: Program, annotation: ESTree.TSType | undefined): boolean =>
    Node.acyclic(false, (type, again) => isClient(program, Node.typeName(type)) || program.is(Node.typeName(type), CONSTRUCTORS) || (type.type === 'TSIntersectionType' && type.types.some((part) => again(part))) || again(Node.as(type, 'TSParenthesizedType')?.typeAnnotation))(annotation);

const batchElement = (program: Program, node: Node): Node => {
    const { name, node: declaration } = program.definition(node) ?? {};
    const declarator = Node.constant(declaration);
    const step = Node.as(declarator?.init, 'YieldExpression');
    const call = step?.delegate === true ? Node.as(step.argument, 'CallExpression') : undefined;
    const batch = call?.arguments.length === 1 && program.is(call.callee, { Effect: ['all'] }) ? call.arguments[0] : undefined;
    const elements = Node.as(batch, 'ArrayExpression')?.elements ?? [];
    const targets = Node.as(declarator?.id, 'ArrayPattern')?.elements;
    const arrayElement = elements.find((_, position) => name !== undefined && targets?.[position] === name && elements.slice(0, position).every((element) => element?.type !== 'SpreadElement'));
    const key = Node.key(Node.as(declarator?.id, 'ObjectPattern')?.properties.find((property) => property.type === 'Property' && property.value === name));
    return key === undefined ? arrayElement : program.property(Node.as(batch, 'ObjectExpression'), key);
};

const isStatement = (program: Program, callee: Node): boolean =>
    Node.acyclic(false, (node, again) => {
        const origin = program.origin(node);
        const isService = (value: Node): boolean => isClient(program, program.origin(value));
        const parameter = program.parameter(node);
        const use = parameter?.position === 0 ? Node.as(Node.argument(parameter.callable, 0)?.callee, 'MemberExpression') : undefined;
        const member = Node.as(origin?.type === 'CallExpression' ? origin.callee : origin, 'MemberExpression');
        const isUnwrapped = Node.key(member) === (member === origin ? 'safe' : 'withoutTransforms');
        const isBound = program.isFixed(node) && (isClientType(program, program.annotation(node)) || (USING_CLIENT.has(Node.key(use) ?? '') && isService(use?.object)) || isService(batchElement(program, node)));
        const isRead = Node.match<boolean>(origin, {
            YieldExpression: ({ delegate, argument }) => delegate && isService(argument),
            CallExpression: ({ callee: reader, arguments: inputs }) => program.is(reader, { Context: ['get', 'getUnsafe'] }) && isService(inputs[1]),
            Identifier: () => origin !== node && again(origin),
        });
        return isRead === true || isBound || (isUnwrapped && again(member?.object));
    })(callee);

// --- [PREDICATES]

const isInspected = (program: Program, callable: NonNullable<ReturnType<Program['callable']>>, body: ESTree.Node, param: ESTree.ParamPattern): boolean => {
    const type = Node.withoutReadonly(Node.annotation(param));
    const predicate = Node.as(Node.as(type, 'TSFunctionType')?.returnType.typeAnnotation, 'TSTypePredicate');
    const isErased = Node.match<boolean>(type, { TSUnionType: ({ types }) => types.some(Node.is('TSUnknownKeyword', 'TSAnyKeyword')), TSIntersectionType: ({ types }) => types.some(Node.is('TSAnyKeyword')) }) === true;
    const isVoided = (node: Node): boolean => node?.parent?.type === 'ExpressionStatement' || Node.owner(node, 'UnaryExpression', 'argument')?.operator === 'void';
    const isInspecting = (reference: Reference): boolean => {
        const { identifier } = reference;
        const { parent } = identifier;
        const isLength = program.isArrayType(type) && Node.access(identifier).name === 'length';
        const isDropped = isVoided(identifier) || (parent.type === 'UnaryExpression' && parent.operator === 'typeof') || isLength || (predicate?.asserts === false && isVoided(Node.call(identifier)));
        return reference.isRead() && !isDropped && parent.type !== 'TSTypeQuery' && parent.type !== 'TSQualifiedName' && Node.contains(body, identifier);
    };
    const isThis = param.type === 'Identifier' && param.name === 'this' && program.has(body, Node.is('ThisExpression'), (child) => child.type === 'ArrowFunctionExpression' || Node.isOwn(child));
    const bindings = program.source.getDeclaredVariables(callable).filter(({ identifiers }) => identifiers.some((identifier) => Node.contains(param, identifier)));
    return !isErased && (isThis || bindings.some(({ references }) => references.some(isInspecting)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const assertions = defineRules(import.meta.url, {
    'no-asserted-row-type': {
        type: 'problem',
        description: 'Report SQL row types asserted with a type argument',
        messages: { asserted: 'Decode rows with `SqlSchema.findAll`, `findOne`, `findOneOption`, or `findNonEmpty`' },
        check: {
            TSTypeParameterInstantiation: (node, program) => {
                const { params, parent } = node;
                const [row] = params;
                const callee = Node.as(parent, 'CallExpression')?.callee ?? Node.as(parent, 'TSInstantiationExpression')?.expression;
                const fields = Node.as(row, 'TSTypeLiteral')?.members;
                const shape = Node.sole(fields);
                const isOpen = shape?.type === 'TSIndexSignature' && shape.parameters[0]?.typeAnnotation.typeAnnotation.type === 'TSStringKeyword' && shape.typeAnnotation.typeAnnotation.type === 'TSUnknownKeyword';
                const isWide = row === undefined || row.type === 'TSObjectKeyword' || fields?.length === 0 || isOpen || program.is(Node.typeName(row), { SqlConnection: ['Row'] });
                const origin = isWide ? undefined : program.origin(callee);
                const unsafe = Node.key(origin) === 'unsafe' ? Node.as(origin, 'MemberExpression')?.object : undefined;
                return origin !== undefined && (program.is(origin, { Statement: ['statement'] }) || isStatement(program, unsafe ?? callee)) && { node, messageId: 'asserted' };
            },
        },
    },
    'no-unchecked-type-predicate': {
        type: 'problem',
        description: 'Report a type predicate over a type parameter the caller chooses and no argument checks',
        messages: { unchecked: 'Derive `{{name}}` from an input the predicate can verify' },
        check: {
            'TSTypeAnnotation > TSTypePredicate': (node, program) => {
                const owner = node.parent?.parent;
                const callable = Node.isCallable(owner) ? owner : undefined;
                const body = callable?.body ?? undefined;
                const generics = (body === undefined ? [] : (callable?.typeParameters?.params ?? [])).map((parameter) => ({ parameter, reads: program.reads(parameter.name) }));
                const inspectedParams = callable === undefined || body === undefined || generics.length === 0 ? [] : callable.params.filter((param) => isInspected(program, callable, body, param));
                const isChecked = ({ parameter, reads }: (typeof generics)[number], visited: ReadonlySet<ESTree.Node> = new Set()): boolean =>
                    !visited.has(parameter) &&
                    (inspectedParams.some((param) => reads.some((read) => Node.contains(param, read))) ||
                        generics.some((other) => other.parameter.constraint !== null && reads.some((read) => other.parameter.constraint !== null && Node.contains(other.parameter.constraint, read)) && isChecked(other, new Set([...visited, parameter]))));
                return generics.map((generic) => generic.parameter.constraint?.type !== 'TSNeverKeyword' && generic.reads.some((read) => Node.contains(node, read)) && !isChecked(generic) && { node: generic.parameter, messageId: 'unchecked', data: { name: generic.parameter.name.name } });
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { assertions };
