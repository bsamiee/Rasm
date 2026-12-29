import type { ESTree, Fix, Scope, Variable } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const MATCHERS = { Match: ['fn', 'type', 'typeTags'] } satisfies Selector;
const COMPILED = {
    ...MATCHERS,
    Schema: /^(?:Array|Literals|NonEmptyArray|Record|Struct|StructWithRest|TaggedStruct|TaggedUnion|Tuple|TupleWithRest|Union|(?:decode|encode)(?:Keys|To)?|fromJsonString|to(?!Type$|Encoded$|Equivalence$|Codec|Iso)[A-Z]\w*)$/v,
    SqlSchema: ['findAll', 'findNonEmpty', 'findOne', 'findOneOption', 'void'],
} satisfies Selector;
const TRANSFORMS = { Schema: ['decode', 'decodeTo', 'encode', 'encodeKeys', 'encodeTo', 'toTaggedUnion'] } satisfies Selector;
const LAZY = new Set(['mapFields', 'memoize', 'suspend']);
const RUNNERS = /(?:^|[\/:])(?:test|vitest)$|^@jest\/globals$/v;
const MATCH_OPERATIONS = new Set(['exec', 'test']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const findRepeats = <A>(items: readonly A[], key: (item: A) => unknown): IteratorObject<readonly A[]> =>
    Map.groupBy(items, key)
        .values()
        .filter((group) => group.length > 1);

// --- [BODIES]

const bindings = (scope: Scope): readonly Variable[] => [
    ...scope.variables.filter(
        ({ defs, identifiers }) =>
            identifiers.length > 0 &&
            defs.every(({ name, type }) => {
                const value = Node.owner(name, 'VariableDeclarator', 'id')?.init ?? Node.owner(name, 'AssignmentPattern', 'left')?.right;
                const init = value === undefined ? undefined : Node.unwrap(value);
                return type !== 'FunctionName' && type !== 'ClassName' && !Node.isCallable(init) && !Node.isClass(init);
            }),
    ),
    ...scope.childScopes.flatMap(bindings),
];

const methodName = ({ key }: ESTree.MethodDefinition): string => (key.type === 'PrivateIdentifier' ? `#${key.name}` : (Node.key(key.parent) ?? ''));

const comparableFunctions = (scope: Scope) => {
    const { block, upper, through, type, set } = scope;
    const callable = type === 'function' && Node.isCallable(block) ? block : undefined;
    const parent = callable?.parent;
    const method = parent?.type === 'MethodDefinition' && parent.kind === 'method' && !parent.computed && parent.decorators.length === 0 && (parent.key.type === 'PrivateIdentifier' || parent.accessibility === 'private') ? parent : undefined;
    const binding = Node.as(Node.constant(parent)?.id, 'Identifier');
    const functionName = callable?.type === 'FunctionDeclaration' && callable.id !== null && upper?.set.get(callable.id.name)?.defs.length === 1 ? callable.id : undefined;
    const node = method?.key ?? (binding?.typeAnnotation === null || binding?.typeAnnotation === undefined ? binding : undefined) ?? functionName;
    const body = Node.returnValue(callable) ?? callable?.body ?? undefined;
    const isTrivial = body === undefined || Node.is('Literal', 'Identifier')(body) || Node.match<readonly unknown[]>(body, { BlockStatement: (statements) => statements.body, ArrayExpression: ({ elements }) => elements, ObjectExpression: ({ properties }) => properties })?.length === 0;
    const isOverloaded = method !== undefined && Node.isClass(upper?.block) && upper.block.body.body.some((member) => member.type === 'MethodDefinition' && member.value.body === null && !member.computed && member.static === method.static && methodName(member) === methodName(method));
    const readsCall = through.some(({ identifier }) => identifier.name === 'eval' || identifier.name === 'arguments') || (set.get('arguments')?.references.length ?? 0) > 0;
    return node === undefined || callable === undefined || isTrivial || isOverloaded || readsCall ? [] : [{ scope, node, callable, method, parts: [callable.typeParameters, ...callable.params, callable.returnType, body].flatMap((part) => part ?? []) }];
};

const spelling = (program: Program, { scope, callable, method, parts }: ReturnType<typeof comparableFunctions>[number]): string => {
    const locals = new Map(
        bindings(scope).flatMap(({ identifiers, references }, position) =>
            [...identifiers, ...references.map(({ identifier }) => identifier)].flatMap((identifier) => {
                const property = Node.as(Node.owner(identifier, 'AssignmentPattern', 'left')?.parent ?? identifier.parent, 'Property');
                return property?.shorthand === true && property.key.range[0] === identifier.range[0] ? [] : [[identifier.range[0], position] as const];
            }),
        ),
    );
    const tokens = parts.map((part) => program.source.getTokens(part));
    return [callable.async, callable.generator, method?.static, callable.params.length, ...tokens.flatMap((part) => [part.length, ...part.flatMap(({ type, range, value }) => [type, locals.get(range[0]) ?? value])])].join('\0');
};

// --- [CONSTANTS]

const outermostPipe = (program: Program, node: ESTree.Node): ESTree.Node => {
    const outer = [Node.call(node.parent), node.parent].find((holder) => program.steps(holder)[0] === node);
    return outer === undefined || outer === null ? node : outermostPipe(program, outer);
};

const isInitial = (program: Program, node: ESTree.Node): boolean => {
    const callback = Node.closest(node, Node.isCallable);
    const generator = Node.as(callback?.parent, 'CallExpression');
    const isService = program.is(generator?.callee, { Effect: ['gen'] }) && generator !== undefined && (Node.key(generator.parent) === 'make' || [Node.head(generator.parent), program.next(generator)?.callee].some((owner) => program.is(owner, { Layer: /./v })));
    return callback === undefined || (isService && isInitial(program, callback));
};

const checkConstant = (program: Program, node: ESTree.Node, callee: ESTree.Node) => {
    const callback = Node.closest(node, Node.isCallable);
    const lazy = Node.enclosing(node, (call) => LAZY.has(Node.key(call.callee) ?? '') || (callback !== undefined && Node.contains(call, callback) && program.is(Node.head(call), { Schema: /./v })));
    const name = Node.as(Node.constant(node.parent)?.id, 'Identifier')?.name;
    const declaration = Node.as(node.parent?.parent, 'VariableDeclaration');
    const statement = program.source.ast.body.find((root) => Node.contains(root, node));
    const isTested = program.source.ast.body.some((root) => root.type === 'ImportDeclaration' && RUNNERS.test(root.source.value));
    const isUnique = (scope: Scope): boolean => name !== undefined && (scope.set.get(name)?.identifiers ?? []).every(({ parent }) => parent === node.parent) && (scope.set.has(name) || scope.through.every(({ identifier, resolved }) => identifier.name !== name || resolved !== null));
    const isDeclared = statement !== undefined && program.references(node).every(({ resolved }) => resolved === null || resolved.identifiers.every((identifier) => identifier.range[0] < statement.range[0] || Node.contains(node, identifier)));
    const isMovable = isDeclared && declaration?.declarations.length === 1 && program.source.scopeManager.scopes.every(isUnique);
    const to = isMovable ? [Edits.remove(program, declaration), { range: [statement.range[0], statement.range[0]], text: `${program.source.getText(declaration)}\n` } satisfies Fix] : undefined;
    return callback !== undefined && !isTested && lazy === undefined && !isInitial(program, node) && program.isClosed(node) && { node, messageId: 'rebuilt' as const, data: { name: program.source.getText(callee) }, to };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const functions = defineRules(import.meta.url, {
    'no-duplicate-body': {
        type: 'suggestion',
        description: 'Find sibling functions that repeat a computation under different local names',
        messages: { duplicate: 'This repeats `{{name}}` on line {{line}}. Keep the computation in one implementation' },
        check: {
            Program: (_, program) =>
                findRepeats(program.source.scopeManager.scopes.flatMap(comparableFunctions), ({ scope }) => scope.upper)
                    .flatMap((siblings) => findRepeats(siblings, (sibling) => spelling(program, sibling)))
                    .flatMap((peers) => {
                        const trees = peers.map(({ node, method, parts }) => ({ node, method, nodes: parts.flatMap((part) => program.all(part, () => true)) }));
                        const portable = trees.filter(({ method, nodes }) => nodes.every((child) => child.type !== 'WithStatement' && (method !== undefined || (!Node.is('ThisExpression', 'Super')(child) && (child.type !== 'MetaProperty' || child.meta.name !== 'new')))));
                        return findRepeats(portable, ({ nodes }) => nodes.map(({ type }) => type).join());
                    })
                    .flatMap(([original, ...copies]) => copies.map(({ node }) => original !== undefined && { node, messageId: 'duplicate' as const, data: { name: program.source.getText(original.node), line: original.node.loc.start.line } }))
                    .toArray(),
        },
    },
    'no-function-scoped-constant': {
        type: 'problem',
        description: 'Report a schema, query, matcher, or pattern built on every call though it reads nothing from its function',
        messages: { rebuilt: { fix: '`{{name}}` reads nothing from its function and is built again on each call, bind it at module or init scope' } },
        uses: COMPILED,
        member: (callee, program) => {
            const call = Node.call(callee);
            const application = Node.call(call);
            const isTransform = program.is(callee, TRANSFORMS);
            const steps = isTransform ? program.steps(call?.parent) : [];
            const position = call === undefined ? -1 : steps.indexOf(call);
            const matcher = call !== undefined && program.is(callee, MATCHERS) ? outermostPipe(program, application ?? call) : call;
            const node = isTransform ? (application ?? (position > 0 ? call : undefined)) : matcher;
            return node !== undefined && Node.enclosing(node, (outer) => program.is(Node.head(outer), COMPILED)) === undefined && steps.slice(0, Math.max(position, 0)).every((step) => program.isClosed(step)) && checkConstant(program, node, callee);
        },
        check: {
            Program: (_, program) =>
                program.globals(new Set(['RegExp'])).map(({ node: callee }) => {
                    const node = Node.invocation(callee);
                    const [pattern, flags] = node?.arguments ?? [];
                    const options = flags === undefined ? '' : program.value(flags)?.value;
                    const isMatch = (read: Node): boolean => {
                        const { name, call } = Node.access(read);
                        return MATCH_OPERATIONS.has(name) && call !== undefined;
                    };
                    const isConfigured = [pattern, flags].some((argument) => argument !== undefined && Node.unwrap(argument).type === 'Identifier');
                    const isStateless = typeof options === 'string' && !/[gy]/v.test(options) && typeof program.value(pattern)?.value === 'string';
                    const uses = program.binding(node);
                    return node !== undefined && isConfigured && isStateless && (uses === undefined ? [node] : program.reads(uses)).every(isMatch) && checkConstant(program, node, callee);
                }),
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { functions };
