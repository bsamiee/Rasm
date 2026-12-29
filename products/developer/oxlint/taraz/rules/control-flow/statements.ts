import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { Template } from '#/ast/template';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const BRANCHES = new Map([
    ['Array', ['onEmpty', 'onNonEmpty']],
    ['Option', ['onNone', 'onSome']],
    ['Result', ['onFailure', 'onSuccess']],
    ['UndefinedOr', ['onUndefined', 'onDefined']],
]);
const BUILDS_EFFECT = { Console: /^[a-z]/v, Effect: /^(?!fn|is[A-Z]|run|.*Unsafe$)[a-z]/v } satisfies Selector;
const PURE = { Function: ['constFalse', 'constNull', 'constTrue', 'constUndefined', 'constVoid', 'identity'] } satisfies Selector;
const CARRIERS = Object.fromEntries(
    ['Cache', 'Channel', 'Deferred', 'Effect', 'Fiber', 'FiberHandle', 'FiberMap', 'FiberSet', 'Layer', 'Pool', 'PubSub', 'Queue', 'RcMap', 'Ref', 'Request', 'RequestResolver', 'Resource', 'Schedule', 'ScopedCache', 'Sink', 'Stream', 'SubscriptionRef', 'SynchronizedRef', 'TxRef'].map((module) => [
        module,
        /^(?!.*Unsafe$)/v,
    ]),
);
const THUNKS = { Effect: ['callback', 'promise', 'sync', 'try', 'tryPromise'] } satisfies Selector;
const TRANSLATED = ['use gpu'];
const REDUCE = ['reduce', 'reduceRight'] as const;
const procedures = new WeakMap<ESTree.Node, boolean>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTransfer = Node.is('AwaitExpression', 'BreakStatement', 'ContinueStatement', 'ReturnStatement', 'ThrowStatement', 'YieldExpression');
const isVoidType = Node.is('TSUndefinedKeyword', 'TSVoidKeyword');
const isHeader = Node.is('ForStatement', 'ForInStatement', 'ForOfStatement');
const isPattern = Node.is('ArrayPattern', 'AssignmentPattern', 'ObjectPattern', 'Property', 'RestElement');
const isNamespace = Node.is('TSModuleDeclaration');

// --- [OUTCOMES]

const isOutput = (node: ESTree.Node): boolean => {
    const { parent } = node;
    return (parent?.type === 'ConditionalExpression' && parent.test !== node) || (parent?.type === 'SequenceExpression' && parent.expressions.at(-1) === node) || (parent !== null && Node.unwrap(parent) === node);
};

const isEffect = (program: Program, result: ESTree.Node): boolean => program.has(Node.unwrap(result), (value) => [value, program.steps(value).at(-1)].some((site) => program.is(Node.head(site), BUILDS_EFFECT)), isOutput);

const outcome = (program: Program, arm: Node): 'effect' | 'value' | undefined => {
    const origin = program.origin(arm);
    const callable = Node.as(program.isFixed(origin) ? program.definition(origin)?.node : undefined, 'FunctionDeclaration') ?? origin;
    const plain = Node.isCallable(callable) && !callable.async && !callable.generator ? callable : undefined;
    const constant = callable?.type === 'CallExpression' && program.is(callable.callee, { Function: ['constant'] }) ? callable : undefined;
    const returnValue = Node.returnValue(plain) ?? constant?.arguments[0];
    const block = returnValue === undefined ? Node.as(plain?.body, 'BlockStatement') : undefined;
    const isLazy =
        program.is(callable, BUILDS_EFFECT) ||
        (returnValue !== undefined && isEffect(program, returnValue)) ||
        (block !== undefined &&
            program.has(
                block,
                (child) => child.type === 'ReturnStatement' && child.argument !== null && isEffect(program, child.argument),
                (child) => Node.isOwn(child) && (child.type !== 'TryStatement' || child.finalizer === null),
            ));
    const isBare = plain?.params.every(({ type }) => type === 'Identifier') === true && (returnValue?.type === 'Literal' || program.isGlobal(returnValue, 'undefined') || program.parameter(returnValue)?.callable === plain || block?.body.length === 0);
    const constantOutcome = program.is(callable, PURE) || constant !== undefined || isBare ? 'value' : undefined;
    return isLazy ? 'effect' : constantOutcome;
};

const isDiscarded = (program: Program, node: ESTree.Node): boolean => {
    const output = program.result(node);
    const { parent } = output;
    const isStatement = parent?.type === 'ExpressionStatement' || (parent?.type === 'UnaryExpression' && parent.operator === 'void') || (parent?.type === 'SequenceExpression' && parent.expressions.at(-1) !== output);
    return isStatement || (parent !== null && parent.type !== 'ConditionalExpression' && isOutput(output) && isDiscarded(program, parent));
};

// --- [HOST_PROCEDURES]

const isVoid = (annotation: ESTree.TSTypeAnnotation | null | undefined): boolean => isVoidType(Node.as(annotation?.typeAnnotation, 'TSFunctionType')?.returnType.typeAnnotation);

const isProtocol = (member: ESTree.MethodDefinition | ESTree.PropertyDefinition): boolean => {
    const owner = member.parent.parent;
    return !member.static && member.key.type !== 'PrivateIdentifier' && Node.isClass(owner) && (member.computed || owner.superClass !== null || (owner.implements ?? []).length > 0);
};

const isHanded = (program: Program, owner: ESTree.Node): boolean =>
    Node.acyclic(false, (node, again) => {
        const { parent } = node;
        const callee = Node.head((Node.owner(node, 'CallExpression', 'arguments') ?? Node.owner(node, 'NewExpression', 'arguments'))?.callee);
        const member = Node.owner(node, 'MethodDefinition', 'value') ?? Node.owner(node, 'PropertyDefinition', 'value');
        const declarator = Node.owner(node, 'VariableDeclarator', 'init');
        const invocation = Node.call(node);
        const namedMember = member === undefined || isProtocol(member) ? undefined : member;
        const holder = namedMember?.parent.parent;
        const isKey = (read: ESTree.Node | null): read is ESTree.MemberExpression =>
            namedMember !== undefined && read?.type === 'MemberExpression' && !read.computed && !namedMember.computed && read.property.type === namedMember.key.type && 'name' in read.property && 'name' in namedMember.key && read.property.name === namedMember.key.name;
        const uses = [
            ...program.reads(declarator?.id ?? Node.as(node, 'FunctionDeclaration')?.id),
            ...(Node.isClass(holder) ? program.reads(holder.id).map((read) => read.parent) : []).filter(isKey),
            ...(namedMember === undefined ? [] : program.all(namedMember.parent, (read) => isKey(read) && read.object.type === 'ThisExpression')),
        ];
        return (
            (callee !== undefined && (program.is(callee, THUNKS) || program.member(callee) === undefined)) ||
            Node.owner(node, 'AssignmentExpression', 'right')?.left.type === 'MemberExpression' ||
            (member !== undefined && (isProtocol(member) || (member.type === 'PropertyDefinition' && isVoid(member.typeAnnotation)))) ||
            isVoid(declarator?.id.typeAnnotation) ||
            invocation?.parent.type === 'ExpressionStatement' ||
            again(Node.owner(invocation, 'ArrowFunctionExpression', 'body')) ||
            again(Node.owner(Node.owner(node, 'Property', 'value'), 'ObjectExpression', 'properties')) ||
            again(parent?.type === 'ReturnStatement' ? Node.closest(parent, Node.isCallable) : Node.owner(node, 'ArrowFunctionExpression', 'body')) ||
            (uses.length > 0 && uses.every((use) => again(use)))
        );
    })(owner);

const isProcedure = (program: Program, owner: ESTree.Node): boolean =>
    procedures.getOrInsertComputed(owner, () => owner.type === 'Program' || (Node.isCallable(owner) && owner.body?.type === 'BlockStatement' && !program.has(owner.body, Node.returnsValue, Node.isOwn) && (isVoidType(owner.returnType?.typeAnnotation) || isHanded(program, owner))));

const branchValue = (node: Node) => {
    const only = Node.sole(Node.statements(node));
    const step = Node.as(Node.as(only, 'ExpressionStatement')?.expression, 'YieldExpression');
    const value = (Node.as(only, 'ReturnStatement') ?? (step?.delegate === true ? step : undefined))?.argument;
    return value === null || value === undefined || value.type === 'ConditionalExpression' ? undefined : { prefix: step === undefined ? 'return' : 'yield*', value };
};

// --- [LOCAL_ARRAYS]

const isOwned = (program: Program, value: ESTree.Node): boolean => {
    const variable = program.variable(program.origin(value));
    const { callable, position } = program.parameter(variable) ?? {};
    const effect = Node.argument(callable, -1);
    const native = Node.argument(callable, 0);
    const nativeSeed = native !== undefined && program.isNative(native.callee, REDUCE) ? native.arguments[1] : undefined;
    const seed = program.is(effect?.callee, { Array: REDUCE }) ? effect?.arguments.at(-2) : nativeSeed;
    const endings = position === 0 && callable !== undefined && callable.body !== null && seed?.type === 'ArrayExpression' ? program.all(callable.body, Node.is('ReturnStatement'), Node.isOwn) : [];
    const keepsSeed = endings.length > 0 && program.isFixed(variable) && endings.every((node) => node.type === 'ReturnStatement' && program.variable(node.argument) === variable);
    return Node.unwrap(value).type === 'Identifier' && (program.isArray(value, 'fresh') || keepsSeed);
};

const isSlot = (program: Program, target: ESTree.Node): boolean => {
    const key = target.type === 'MemberExpression' ? program.key(target) : undefined;
    return target.type === 'MemberExpression' && key !== undefined && (key === 'length' || (key === String(Number(key) >>> 0) && Number(key) < 2 ** 32 - 1)) && isOwned(program, target.object);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const statements = defineRules(import.meta.url, {
    'no-discarded-branch': {
        type: 'problem',
        description: 'Report a match or projection in statement position, which drops its value or lazy effect',
        messages: { effect: 'This statement discards an unevaluated Effect. Compose the returned effects or sequence the work with `Effect.forEach`', value: 'This computation discards every branch value. Remove the unused projection and preserve any eager input evaluation' },
        uses: { Array: ['map', 'match'], Option: ['flatMap', 'map', 'match'], Result: ['flatMap', 'map', 'match'], UndefinedOr: ['map', 'match'] },
        member: (member, program) => {
            const step = program.application(member);
            const { module = '', name } = program.member(member) ?? {};
            const [handler] = step?.rest ?? [];
            const handlers = name === 'match' ? BRANCHES.get(module)?.map((branch) => program.property(handler, branch)) : [handler];
            const outputs = step?.rest.length === 1 && isDiscarded(program, step.node) ? handlers?.map((arm) => outcome(program, arm)) : undefined;
            const isLazy = outputs?.includes('effect') === true;
            return step !== undefined && (isLazy || outputs?.every((each) => each === 'value') === true) && { node: step.node, messageId: isLazy ? 'effect' : 'value' };
        },
    },
    'no-immediately-invoked-function': {
        type: 'suggestion',
        description: 'Report a function called where it is written',
        messages: { invoked: { fix: 'The function runs where it is written, bind its steps in the enclosing body' } },
        check: {
            Program: (_, program) =>
                program.source.scopeManager.scopes.map(({ block, set, type }) => {
                    const callable = type === 'function' && Node.isCallable(block) && !block.async && !block.generator ? block : undefined;
                    const node = callable && Node.call(Node.outer(callable));
                    const body = callable?.body ?? undefined;
                    const last = Node.as(body, 'BlockStatement')?.body.at(-1);
                    const isNamed = callable?.type === 'FunctionExpression' && program.reads(callable.id).length > 0;
                    const readsCall =
                        callable?.type === 'FunctionExpression' &&
                        ((set.get('arguments')?.references.length ?? 0) > 0 ||
                            program.has(
                                body ?? callable,
                                (local) => local.type === 'ThisExpression' || (local.type === 'MetaProperty' && local.meta.name === 'new'),
                                (child) => Node.isOwn(child) || child.type === 'ArrowFunctionExpression',
                            ));
                    const declarator = Node.owner(node, 'VariableDeclarator', 'init');
                    const statement = Node.as(node?.parent, 'ExpressionStatement', 'ReturnStatement') ?? (Node.as(declarator?.parent, 'VariableDeclaration')?.declarations.length === 1 ? declarator?.parent : undefined);
                    const owner = statement?.parent?.type === 'ExportNamedDeclaration' ? statement.parent.parent : statement?.parent;
                    const $value = node?.arguments.length === 0 && callable?.params.length === 0 ? Node.returnValue(callable) : undefined;
                    return (
                        node !== undefined &&
                        !node.optional &&
                        body !== undefined &&
                        !isNamed &&
                        !readsCall &&
                        ($value !== undefined || Node.is('BlockStatement', 'Program', 'StaticBlock')(owner)) &&
                        !program.has(
                            body,
                            (local) => (local.type === 'ReturnStatement' && local !== last && body.type === 'BlockStatement') || (local.type === 'VariableDeclaration' && (local.kind === 'using' || local.kind === 'await using')) || (local.type === 'CallExpression' && program.isGlobal(local.callee, 'eval')),
                            Node.isOwn,
                        ) && { node, messageId: 'invoked', to: $value && Template.of('$value').write(program, node, { $value }) }
                    );
                }),
        },
    },
    'no-imperative': {
        type: 'suggestion',
        description: 'Report mutable bindings, loops, and statement branches, naming the expression member that replaces each',
        directives: TRANSLATED,
        messages: {
            binding: 'Bind with `const` from one expression, state carried across steps is a fold, `Array.mapAccum`, or a `Ref`',
            loop: 'Name the loop by the member doing it: an `Array` or `Iterator` traversal, `Array.mapAccum`, `Effect.forEach`, or a `Stream`',
            value: { fix: 'Choose the value with a ternary, `Match`, or a table read by key, and continue a present or failed value with `Option` or `Result` combinators' },
            effect: { fix: 'Choose the effect with a ternary between two effects (`test ? run : Effect.void`), `Effect.when` for a condition that is itself an effect, or `Effect.filterOrFail`, and continue a present or failed value with `Option` or `Result` combinators' },
            traversal: 'Select independent items with `filter` or `Array.filterMap`. When decisions depend on earlier writes, sequence them in an `Effect.forEach`',
            host: { fix: 'A host procedure keeps one `if` with no `else` and no `return`, `throw`, `break`, `continue`, `await`, or `yield` in its body' },
        },
        check: {
            VariableDeclaration: (node) => (node.kind === 'let' || node.kind === 'var') && !isHeader(node.parent) && node.declare !== true && Node.closest(node, isNamespace)?.declare !== true && { node, messageId: 'binding' },
            IfStatement: (node, program) => {
                const { test, consequent, alternate, parent } = node;
                const owner = program.source.getScope(node).variableScope.block;
                const isGuard = Node.sole(Node.statements(consequent))?.type === 'ThrowStatement' && !program.effects.used;
                const runsEffect = program.has(node, (child) => (child.type === 'YieldExpression' && child.delegate) || (child.type === 'CallExpression' && program.is(child.callee, CARRIERS)), Node.isOwn);
                const consumer = Node.owner(owner, 'CallExpression', 'arguments')?.callee;
                const callback = program.is(consumer, { Array: ['forEach'] }) || program.isNative(consumer, ['forEach']) ? 'traversal' : undefined;
                const host = callback ?? (isProcedure(program, owner) ? 'host' : 'value');
                const messageId = runsEffect ? 'effect' : host;
                const isMain = parent.type === 'Program' && Template.of('import.meta.main').match(program, test) !== undefined;
                const isExempt = alternate === null && (isGuard || ((messageId === 'host' || isMain) && !program.has(consequent, isTransfer, Node.isOwn)));

                const then = branchValue(consequent);
                const nextReturn = alternate === null && then?.prefix === 'return' && parent.type === 'BlockStatement' ? Node.as(parent.body[parent.body.indexOf(node) + 1], 'ReturnStatement') : undefined;
                const otherwise = branchValue(alternate ?? nextReturn);
                const isSkip = alternate === null && then?.prefix === 'yield*' && program.is(Node.head(owner.parent), { Effect: ['fn', 'fnUntraced', 'gen'] });
                const isChoice = then !== undefined && (isSkip || otherwise?.prefix === then.prefix) && messageId !== 'traversal';
                const captures = { $test: test, ...(then !== undefined && { $then: then.value }), ...(otherwise !== undefined && { $else: otherwise.value }) };
                const choice = isChoice ? Template.of(isSkip ? '$test ? $then : Effect.void' : '$test ? $then : $else').write(program, node, captures, (text) => `${then.prefix} ${text};`) : undefined;
                const to = nextReturn === undefined ? choice : choice?.concat({ range: [node.range[1], nextReturn.range[1]], text: '' });
                return !isExempt && Node.owner(node, 'IfStatement', 'alternate') === undefined && { node, messageId, to };
            },
            SwitchStatement: (node) =>
                node.cases.length > 1 && node.cases.some(({ test }) => test === null) && node.cases.every(({ test, consequent: [only, ...others] }) => (test === null || test.type === 'Literal') && others.length === 0 && (only === undefined || Node.returnsValue(only))) && { node, messageId: 'value' },
            ForStatement: (node, program) => {
                const { init, test, update, body } = node;
                const [counter, ...counters] = init?.type === 'VariableDeclaration' && init.kind === 'let' ? init.declarations : [];
                const step = Node.match<Node>(update, { UpdateExpression: ({ operator, argument }) => (operator === '++' ? argument : undefined), AssignmentExpression: ({ operator, left, right }) => (operator === '+=' && Node.isLiteral(right, 1) ? left : undefined) });
                const expression = Node.as(Node.sole(Node.statements(body)), 'ExpressionStatement')?.expression;
                const call = Node.as(expression?.type === 'AwaitExpression' ? expression.argument : expression, 'CallExpression');
                const isCounter = (operand: Node) => operand?.type === 'Identifier' && program.variable(operand) === program.variable(counter?.id);
                const isGiven = (operand: Node) => program.parameter(operand)?.callable === program.source.getScope(node).variableScope.block;
                const isRepeat =
                    counters.length === 0 &&
                    counter?.init?.type === 'Literal' &&
                    typeof counter.init.value === 'number' &&
                    isCounter(step) &&
                    test?.type === 'BinaryExpression' &&
                    test.operator === '<' &&
                    isCounter(test.left) &&
                    isGiven(test.right) &&
                    call?.arguments.length === 0 &&
                    !call.optional &&
                    isGiven(call.callee);
                return !isRepeat && { node, messageId: 'loop' };
            },
            'DoWhileStatement, ForInStatement, ForOfStatement, WhileStatement': (node) => ({ node, messageId: 'loop' }),
        },
    },
    'no-local-array-mutation': {
        type: 'suggestion',
        description: 'Report in-place mutation of a locally built array',
        directives: TRANSLATED,
        messages: { mutation: '`.{{method}}()` mutates a local array in place. Build its final contents with `Array` transforms, `toSorted`/`toReversed`/`toSpliced`, or a collection builder', indexed: 'This write mutates a local array slot or length. Compute its final elements with a traversal' },
        methods: ['copyWithin', 'fill', 'pop', 'push', 'reverse', 'shift', 'sort', 'splice', 'unshift'],
        call: (node, program) => {
            const method = program.key(node.callee) ?? '';
            const isEmpty = (method === 'push' || method === 'unshift') && node.arguments.length === 0;
            return !isEmpty && isOwned(program, node.callee.object) && { node, messageId: 'mutation', data: { method } };
        },
        check: {
            AssignmentExpression: (node, program) =>
                program.has(
                    node.left,
                    (target) => isSlot(program, target),
                    (child) => Node.isWrapper(child.parent) || (isPattern(child.parent) && (child.parent.type !== 'AssignmentPattern' || child.parent.left === child) && (child.parent.type !== 'Property' || child.parent.value === child)),
                ) && { node, messageId: 'indexed' },
            UpdateExpression: (node, program) => isSlot(program, node.argument) && { node, messageId: 'indexed' },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { statements };
