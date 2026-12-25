import type { ESTree, Reference } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const SQL = /^(?:effect\/sql|@effect\/sql-[^\/]+)(?:\/|$)/v;
const CONSTRUCTORS = { SqlClient: ['Base'], Statement: ['Constructor'] };
const USING_CLIENT = new Set(['use', 'useSync']);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SQL_CLIENTS]

const isClient = (program: Program, node: Site): boolean => {
    const { module = '', name, source = '' } = program.member(node) ?? {};
    return module === name && module.endsWith('Client') && SQL.test(source);
};

const isClientType = (program: Program, annotation: ESTree.TSType | null | undefined): boolean =>
    Nodes.match<boolean>(annotation, { TSTypeReference: ({ typeName }) => isClient(program, typeName) || program.is(typeName, CONSTRUCTORS), TSIntersectionType: ({ types }) => types.some((entry) => isClientType(program, entry)), TSParenthesizedType: ({ typeAnnotation }) => isClientType(program, typeAnnotation) }) ===
    true;

const collected = (program: Program, node: Site): Site => {
    const { name, node: declaration } = program.definition(node) ?? {};
    const declarator = Nodes.constant(declaration);
    const step = Nodes.as(declarator?.init, 'YieldExpression');
    const call = step?.delegate === true ? Nodes.as(step.argument, 'CallExpression') : undefined;
    const batch = call?.arguments.length === 1 && program.is(call.callee, { Effect: ['all'] }) ? call.arguments[0] : undefined;
    const elements = Nodes.as(batch, 'ArrayExpression')?.elements ?? [];
    const targets = Nodes.as(declarator?.id, 'ArrayPattern')?.elements;
    const placed = elements.find((_, position) => name !== undefined && targets?.[position] === name && elements.slice(0, position).every((element) => element?.type !== 'SpreadElement'));
    const key = Nodes.key(Nodes.as(declarator?.id, 'ObjectPattern')?.properties.find((property) => property.type === 'Property' && property.value === name));
    return key === undefined ? placed : program.property(Nodes.as(batch, 'ObjectExpression'), key);
};

const isStatement = (program: Program, node: Site, seen: ReadonlySet<ESTree.Node> = new Set()): boolean => {
    const origin = program.origin(node);
    const isService = (held: Site): boolean => isClient(program, program.origin(held));
    const next = (held: Site): boolean => origin !== undefined && isStatement(program, held, new Set([...seen, origin]));
    const parameter = program.parameter(node);
    const use = parameter?.position === 0 ? Nodes.as(Nodes.argument(parameter.callable, 0)?.callee, 'MemberExpression') : undefined;
    const member = Nodes.as(origin?.type === 'CallExpression' ? origin.callee : origin, 'MemberExpression');
    const isUnwrapped = Nodes.key(member) === (member === origin ? 'safe' : 'withoutTransforms');
    const isBound = program.isFixed(node) && (isClientType(program, program.annotation(node)) || (USING_CLIENT.has(Nodes.key(use) ?? '') && isService(use?.object)) || isService(collected(program, node)));
    const isRead = Nodes.match<boolean>(origin, { YieldExpression: ({ delegate, argument }) => delegate && isService(argument), CallExpression: ({ callee, arguments: args }) => program.is(callee, { Context: ['get', 'getUnsafe'] }) && isService(args[1]), Identifier: () => origin !== node && next(origin) });
    return origin !== undefined && !seen.has(origin) && (isRead === true || isBound || (isUnwrapped && next(member?.object)));
};

// --- [PREDICATES]

const isInspected = (program: Program, callable: ESTree.Function | ESTree.ArrowFunctionExpression, body: ESTree.Node, param: ESTree.ParamPattern): boolean => {
    const type = Nodes.mutable(Nodes.annotation(param));
    const predicate = Nodes.as(Nodes.as(type, 'TSFunctionType')?.returnType.typeAnnotation, 'TSTypePredicate');
    const isErased = Nodes.match<boolean>(type, { TSUnionType: ({ types }) => types.some(Nodes.is('TSUnknownKeyword', 'TSAnyKeyword')), TSIntersectionType: ({ types }) => types.some(Nodes.is('TSAnyKeyword')) }) === true;
    const isVoided = (node: Site): boolean => node?.parent?.type === 'ExpressionStatement' || Nodes.owner(node, 'UnaryExpression', 'argument')?.operator === 'void';
    const isInspecting = (reference: Reference): boolean => {
        const { identifier } = reference;
        const { parent } = identifier;
        const isLength = program.isArrayType(type) && Nodes.key(Nodes.owner(identifier, 'MemberExpression', 'object')) === 'length';
        const isDropped = isVoided(identifier) || (parent.type === 'UnaryExpression' && parent.operator === 'typeof') || isLength || (predicate?.asserts === false && isVoided(Nodes.call(identifier)));
        return reference.isRead() && !isDropped && parent.type !== 'TSTypeQuery' && parent.type !== 'TSQualifiedName' && Nodes.contains(body, identifier);
    };
    const isThis = param.type === 'Identifier' && param.name === 'this' && program.has(body, Nodes.is('ThisExpression'), (child) => child.type === 'ArrowFunctionExpression' || Nodes.isOwn(child));
    const bindings = program.source.getDeclaredVariables(callable).filter(({ identifiers }) => identifiers.some((identifier) => Nodes.contains(param, identifier)));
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
                const callee = Nodes.as(parent, 'CallExpression')?.callee ?? Nodes.as(parent, 'TSInstantiationExpression')?.expression;
                const fields = Nodes.as(row, 'TSTypeLiteral')?.members;
                const [shape, ...others] = fields ?? [];
                const isOpen = shape?.type === 'TSIndexSignature' && others.length === 0 && shape.parameters[0]?.typeAnnotation.typeAnnotation.type === 'TSStringKeyword' && shape.typeAnnotation.typeAnnotation.type === 'TSUnknownKeyword';
                const isWide = row === undefined || row.type === 'TSObjectKeyword' || fields?.length === 0 || isOpen || program.is(Nodes.as(row, 'TSTypeReference')?.typeName, { SqlConnection: ['Row'] });
                const origin = isWide ? undefined : program.origin(callee);
                const unsafe = Nodes.key(origin) === 'unsafe' ? Nodes.as(origin, 'MemberExpression')?.object : undefined;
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
                const callable = Nodes.isCallable(owner) ? owner : undefined;
                const body = callable?.body ?? undefined;
                const generics = (body === undefined ? [] : (callable?.typeParameters?.params ?? [])).map((parameter) => ({ parameter, reads: program.reads(parameter.name) }));
                const inspected = callable === undefined || body === undefined || generics.length === 0 ? [] : callable.params.filter((param) => isInspected(program, callable, body, param));
                const isChecked = ({ parameter, reads }: (typeof generics)[number], seen: ReadonlySet<ESTree.Node> = new Set()): boolean =>
                    !seen.has(parameter) &&
                    (inspected.some((param) => reads.some((read) => Nodes.contains(param, read))) ||
                        generics.some((other) => other.parameter.constraint !== null && reads.some((read) => other.parameter.constraint !== null && Nodes.contains(other.parameter.constraint, read)) && isChecked(other, new Set([...seen, parameter]))));
                return generics.map((generic) => generic.parameter.constraint?.type !== 'TSNeverKeyword' && generic.reads.some((read) => Nodes.contains(node, read)) && !isChecked(generic) && { node: generic.parameter, messageId: 'unchecked', data: { name: generic.parameter.name.name } });
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { assertions };
