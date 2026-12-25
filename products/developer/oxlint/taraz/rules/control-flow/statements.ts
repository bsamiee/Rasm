import type { ESTree, FixFn } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { Templates } from '#/ast/templates';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const BRANCHES = new Map([
    ['Array', ['onEmpty', 'onNonEmpty']],
    ['Option', ['onNone', 'onSome']],
    ['Result', ['onFailure', 'onSuccess']],
    ['UndefinedOr', ['onUndefined', 'onDefined']],
]);
const LAZY = { Console: ['debug', 'error', 'info', 'log', 'warn'], Effect: ['callback', 'die', 'fail', 'failSync', 'gen', 'log', 'logDebug', 'logError', 'logInfo', 'logWarning', 'promise', 'sleep', 'succeed', 'suspend', 'sync', 'try', 'tryPromise'] };
const COMPOSED = { Effect: ['andThen', 'as', 'catch', 'catchCause', 'catchTag', 'ensuring', 'flatMap', 'map', 'onExit', 'provide', 'retry', 'tap', 'when', 'withSpan'] };
const UNARY = { Effect: ['asVoid', 'scoped'] };
const SUSPENDED = { Effect: ['interrupt', 'never'] };
const PURE = { Function: ['constFalse', 'constNull', 'constTrue', 'constUndefined', 'constVoid', 'identity'] };
const CARRIERS = Object.fromEntries(
    ['Cache', 'Channel', 'Deferred', 'Effect', 'Fiber', 'FiberHandle', 'FiberMap', 'FiberSet', 'Layer', 'Pool', 'PubSub', 'Queue', 'RcMap', 'Ref', 'Request', 'RequestResolver', 'Resource', 'Schedule', 'ScopedCache', 'Sink', 'Stream', 'SubscriptionRef', 'SynchronizedRef', 'TxRef'].map((module) => [
        module,
        /^(?!.*Unsafe$)/v,
    ]),
);
const THUNKS = { Effect: ['callback', 'promise', 'sync', 'try', 'tryPromise'] };
const TRANSLATED = ['use gpu'];
const EACH = new Set(['forEach']);
const MUTATORS = new Set(['copyWithin', 'fill', 'pop', 'push', 'reverse', 'shift', 'sort', 'splice', 'unshift']);
const REDUCE = ['reduce', 'reduceRight'];
const procedures = new WeakMap<ESTree.Node, boolean>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTransfer = Nodes.is('AwaitExpression', 'BreakStatement', 'ContinueStatement', 'ReturnStatement', 'ThrowStatement', 'YieldExpression');
const isVoidType = Nodes.is('TSUndefinedKeyword', 'TSVoidKeyword');
const isHeader = Nodes.is('ForStatement', 'ForInStatement', 'ForOfStatement');
const isTarget = Nodes.is('ArrayPattern', 'AssignmentPattern', 'ObjectPattern', 'Property', 'RestElement', 'TSAsExpression', 'TSNonNullExpression', 'TSSatisfiesExpression');
const isNamespace = Nodes.is('TSModuleDeclaration');
const returnsValue = (node: ESTree.Node): boolean => node.type === 'ReturnStatement' && node.argument !== null;

// --- [OUTCOMES]

const isOutput = (node: ESTree.Node): boolean => {
    const { parent } = node;
    return (parent?.type === 'ConditionalExpression' && parent.test !== node) || (parent?.type === 'SequenceExpression' && parent.expressions.at(-1) === node) || (parent !== null && Nodes.unwrap(parent) === node);
};

const isEffect = (program: Program, result: ESTree.Node): boolean =>
    program.has(
        Nodes.unwrap(result),
        (value) => {
            const call = Nodes.as(value, 'CallExpression');
            const last = program.steps(value).at(-1);
            const isComposed = call !== undefined && (call.arguments.length > 1 || call.callee.type === 'CallExpression') && program.is(Nodes.head(call), COMPOSED);
            return program.is(value, SUSPENDED) || program.is(call?.callee, LAZY) || program.is(call?.callee, UNARY) || isComposed || program.is(last, UNARY) || program.is(Nodes.as(last, 'CallExpression')?.callee, COMPOSED);
        },
        isOutput,
    );

const outcome = (program: Program, arm: Site): 'effect' | 'value' | undefined => {
    const origin = program.origin(arm);
    const callable = Nodes.as(program.isFixed(origin) ? program.definition(origin)?.node : undefined, 'FunctionDeclaration') ?? origin;
    const plain = Nodes.isCallable(callable) && !callable.async && !callable.generator ? callable : undefined;
    const constant = callable?.type === 'CallExpression' && program.is(callable.callee, { Function: ['constant'] }) ? callable : undefined;
    const returned = Nodes.returned(plain) ?? constant?.arguments[0];
    const block = returned === undefined ? Nodes.as(plain?.body, 'BlockStatement') : undefined;
    const isLazy =
        program.is(callable, LAZY) ||
        (returned !== undefined && isEffect(program, returned)) ||
        (block !== undefined &&
            program.has(
                block,
                (child) => child.type === 'ReturnStatement' && child.argument !== null && isEffect(program, child.argument),
                (child) => Nodes.isOwn(child) && (child.type !== 'TryStatement' || child.finalizer === null),
            ));
    const isBare = plain?.params.every(({ type }) => type === 'Identifier') === true && (returned?.type === 'Literal' || program.isGlobal(returned, 'undefined') || program.parameter(returned)?.callable === plain || block?.body.length === 0);
    const settled = program.is(callable, PURE) || constant !== undefined || isBare ? 'value' : undefined;
    return isLazy ? 'effect' : settled;
};

const isDiscarded = (program: Program, node: ESTree.Node): boolean => {
    const output = program.result(node);
    const { parent } = output;
    const isStatement = parent?.type === 'ExpressionStatement' || (parent?.type === 'UnaryExpression' && parent.operator === 'void') || (parent?.type === 'SequenceExpression' && parent.expressions.at(-1) !== output);
    return isStatement || (parent !== null && parent.type !== 'ConditionalExpression' && isOutput(output) && isDiscarded(program, parent));
};

// --- [HOST_PROCEDURES]

const isVoid = (annotation: ESTree.TSTypeAnnotation | null | undefined): boolean => isVoidType(Nodes.as(annotation?.typeAnnotation, 'TSFunctionType')?.returnType.typeAnnotation);

const isProtocol = (member: ESTree.MethodDefinition | ESTree.PropertyDefinition): boolean => {
    const owner = member.parent.parent;
    return !member.static && member.key.type !== 'PrivateIdentifier' && Nodes.isClass(owner) && (member.computed || owner.superClass !== null || (owner.implements ?? []).length > 0);
};

const isHanded = (program: Program, node: Site, seen: ReadonlySet<ESTree.Node> = new Set()): boolean => {
    const parent = node?.parent;
    const next = (held: Site): boolean => node !== null && node !== undefined && isHanded(program, held, new Set([...seen, node]));
    const callee = Nodes.head((Nodes.owner(node, 'CallExpression', 'arguments') ?? Nodes.owner(node, 'NewExpression', 'arguments'))?.callee);
    const member = Nodes.owner(node, 'MethodDefinition', 'value') ?? Nodes.owner(node, 'PropertyDefinition', 'value');
    const declarator = Nodes.owner(node, 'VariableDeclarator', 'init');
    const invoked = Nodes.call(node);
    const keyed = member === undefined || isProtocol(member) ? undefined : member;
    const holder = keyed?.parent.parent;
    const isKey = (held: ESTree.Node): held is ESTree.MemberExpression => keyed !== undefined && held.type === 'MemberExpression' && !held.computed && !keyed.computed && held.property.type === keyed.key.type && 'name' in held.property && 'name' in keyed.key && held.property.name === keyed.key.name;
    const uses = [
        ...program.reads(declarator?.id ?? Nodes.as(node, 'FunctionDeclaration')?.id),
        ...(Nodes.isClass(holder) ? program.reads(holder.id).flatMap(({ parent: read }) => (read !== null && isKey(read) ? [read] : [])) : []),
        ...(keyed === undefined ? [] : program.all(keyed.parent, (held) => isKey(held) && held.object.type === 'ThisExpression')),
    ];
    return (
        node !== null &&
        node !== undefined &&
        !seen.has(node) &&
        ((callee !== undefined && (program.is(callee, THUNKS) || program.member(callee) === undefined)) ||
            Nodes.owner(node, 'AssignmentExpression', 'right')?.left.type === 'MemberExpression' ||
            (member !== undefined && (isProtocol(member) || (member.type === 'PropertyDefinition' && isVoid(member.typeAnnotation)))) ||
            isVoid(declarator?.id.typeAnnotation) ||
            invoked?.parent.type === 'ExpressionStatement' ||
            next(Nodes.owner(invoked, 'ArrowFunctionExpression', 'body')) ||
            next(Nodes.owner(Nodes.owner(node, 'Property', 'value'), 'ObjectExpression', 'properties')) ||
            next(parent?.type === 'ReturnStatement' ? Nodes.closest(parent, Nodes.isCallable) : Nodes.owner(node, 'ArrowFunctionExpression', 'body')) ||
            (uses.length > 0 && uses.every(next)))
    );
};

const isProcedure = (program: Program, owner: ESTree.Node): boolean =>
    procedures.getOrInsertComputed(owner, () => owner.type === 'Program' || (Nodes.isCallable(owner) && owner.body?.type === 'BlockStatement' && !program.has(owner.body, returnsValue, Nodes.isOwn) && (isVoidType(owner.returnType?.typeAnnotation) || isHanded(program, owner))));

const settled = (node: Site) => {
    const [only, ...others] = Nodes.as(node, 'BlockStatement')?.body ?? [node];
    const step = Nodes.as(Nodes.as(only, 'ExpressionStatement')?.expression, 'YieldExpression');
    const value = others.length > 0 ? undefined : (Nodes.as(only, 'ReturnStatement') ?? (step?.delegate === true ? step : undefined))?.argument;
    return value === null || value === undefined || value.type === 'ConditionalExpression' ? undefined : { prefix: step === undefined ? 'return' : 'yield*', value };
};

// --- [LOCAL_ARRAYS]

const isOwned = (program: Program, value: ESTree.Node): boolean => {
    const { callable, position } = program.parameter(program.origin(value)) ?? {};
    const call = Nodes.as(callable?.parent, 'CallExpression');
    const effect = position === 0 && program.is(call?.callee, { Array: REDUCE }) && call !== undefined ? program.applied(call.callee) : undefined;
    const native = position === 0 && Nodes.argument(callable, 0) !== undefined && call !== undefined && program.isNative(call.callee, new Set(REDUCE)) ? call.arguments[1] : undefined;
    const seed = (effect?.subject !== undefined && effect.rest[1] === callable ? effect.rest[0] : undefined) ?? native;
    const endings = callable !== undefined && callable.body !== null && seed?.type === 'ArrayExpression' ? program.all(callable.body, Nodes.is('ReturnStatement'), Nodes.isOwn) : [];
    const variable = program.variable(program.origin(value));
    const keepsSeed = endings.length > 0 && program.isFixed(variable) && endings.every((node) => node.type === 'ReturnStatement' && program.variable(node.argument) === variable);
    return Nodes.unwrap(value).type === 'Identifier' && (program.isArray(value, 'fresh') || keepsSeed);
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
            const step = program.applied(member);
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
            CallExpression: (node, program) => {
                const called = Nodes.unwrap(node.callee);
                const body = Nodes.isCallable(called) && !called.async && !called.generator && !node.optional ? called.body : null;
                const last = Nodes.as(body, 'BlockStatement')?.body.at(-1);
                const isNamed = called.type === 'FunctionExpression' && program.source.getDeclaredVariables(called).some(({ defs, references }) => references.length > 0 && defs.some(({ type }) => type === 'FunctionName'));
                const declarator = Nodes.owner(node, 'VariableDeclarator', 'init');
                const statement = Nodes.as(node.parent, 'ExpressionStatement', 'ReturnStatement') ?? (Nodes.as(declarator?.parent, 'VariableDeclaration')?.declarations.length === 1 ? declarator?.parent : undefined);
                const owner = statement?.parent?.type === 'ExportNamedDeclaration' ? statement.parent.parent : statement?.parent;
                const expression = node.arguments.length === 0 && Nodes.isCallable(called) && called.params.length === 0 ? Nodes.returned(called) : undefined;
                return (
                    body !== null &&
                    !isNamed &&
                    !program.has(
                        body,
                        (local) => (local.type === 'ReturnStatement' && local !== last && body.type === 'BlockStatement') || (local.type === 'VariableDeclaration' && (local.kind === 'using' || local.kind === 'await using')) || (local.type === 'CallExpression' && program.isGlobal(local.callee, 'eval')),
                        Nodes.isOwn,
                    ) &&
                    (called.type !== 'FunctionExpression' ||
                        !program.has(
                            body,
                            (local) => local.type === 'ThisExpression' || (local.type === 'Identifier' && local.name === 'arguments') || (local.type === 'MetaProperty' && local.meta.name === 'new'),
                            (child) => Nodes.isOwn(child) || child.type === 'ArrowFunctionExpression',
                        )) &&
                    (expression !== undefined || Nodes.is('BlockStatement', 'Program', 'StaticBlock')(owner)) && { node, messageId: 'invoked', to: expression && Edits.to(program, node, '$value', { $value: expression }) }
                );
            },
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
            VariableDeclaration: (node) => (node.kind === 'let' || node.kind === 'var') && !isHeader(node.parent) && node.declare !== true && Nodes.closest(node, isNamespace)?.declare !== true && { node, messageId: 'binding' },
            IfStatement: (node, program) => {
                const { test, consequent, alternate, parent } = node;
                const owner = program.source.getScope(node).variableScope.block;
                const [only, ...others] = Nodes.as(consequent, 'BlockStatement')?.body ?? [consequent];
                const isGuard = only?.type === 'ThrowStatement' && others.length === 0 && !program.runsEffect;
                const runsEffect = program.has(node, (held) => (held.type === 'YieldExpression' && held.delegate) || (held.type === 'CallExpression' && program.is(held.callee, CARRIERS)), Nodes.isOwn);
                const consumer = Nodes.owner(owner, 'CallExpression', 'arguments')?.callee;
                const callback = program.is(consumer, { Array: ['forEach'] }) || program.isNative(consumer, EACH) ? 'traversal' : undefined;
                const host = callback ?? (isProcedure(program, owner) ? 'host' : 'value');
                const messageId = runsEffect ? 'effect' : host;
                const isMain = parent.type === 'Program' && Templates.match(program, 'import.meta.main', test) !== undefined;
                const isExempt = alternate === null && (isGuard || ((messageId === 'host' || isMain) && !program.has(consequent, isTransfer, Nodes.isOwn)));

                const then = settled(consequent);
                const following = alternate === null && then?.prefix === 'return' && parent.type === 'BlockStatement' ? Nodes.as(parent.body[parent.body.indexOf(node) + 1], 'ReturnStatement') : undefined;
                const otherwise = settled(alternate ?? following);
                const isSkip = alternate === null && then?.prefix === 'yield*' && program.is(Nodes.head(owner.parent), { Effect: ['fn', 'fnUntraced', 'gen'] });
                const losesComment = following !== undefined && program.source.getCommentsBefore(following).length + program.source.getCommentsInside(following).length > 0;
                const isChoice = then !== undefined && !losesComment && (isSkip || otherwise?.prefix === then.prefix) && messageId !== 'traversal';
                const captures = { $test: test, ...(then !== undefined && { $then: then.value }), ...(otherwise !== undefined && { $else: otherwise.value }) };
                const to: FixFn = (fixer) => {
                    const edits = Edits.to(program, node, isSkip ? '$test ? $then : Effect.void' : '$test ? $then : $else', captures, (text) => `${then?.prefix ?? ''} ${text};`)(fixer);
                    return Array.isArray(edits) && following !== undefined ? [...edits, fixer.removeRange([node.range[1], following.range[1]])] : edits;
                };
                return !isExempt && Nodes.owner(node, 'IfStatement', 'alternate') === undefined && { node, messageId, to: isChoice ? to : undefined };
            },
            SwitchStatement: (node) => node.cases.length > 1 && node.cases.some(({ test }) => test === null) && node.cases.every(({ test, consequent: [only, ...others] }) => (test === null || test.type === 'Literal') && others.length === 0 && (only === undefined || returnsValue(only))) && { node, messageId: 'value' },
            ForStatement: (node, program) => {
                const { init, test, update, body } = node;
                const [counter, ...counters] = init?.type === 'VariableDeclaration' && init.kind === 'let' ? init.declarations : [];
                const step = Nodes.match<Site>(update, { UpdateExpression: ({ operator, argument }) => (operator === '++' ? argument : undefined), AssignmentExpression: ({ operator, left, right }) => (operator === '+=' && Nodes.isLiteral(right, 1) ? left : undefined) });
                const [only, ...others] = Nodes.as(body, 'BlockStatement')?.body ?? [body];
                const expression = Nodes.as(only, 'ExpressionStatement')?.expression;
                const call = Nodes.as(expression?.type === 'AwaitExpression' ? expression.argument : expression, 'CallExpression');
                const isCounter = (held: Site) => held?.type === 'Identifier' && program.variable(held) === program.variable(counter?.id);
                const isGiven = (held: Site) => program.parameter(held)?.callable === program.source.getScope(node).variableScope.block;
                const isRepeat =
                    counters.length + others.length === 0 &&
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
        check: {
            CallExpression: (node, program) => {
                const { callee } = node;
                const method = program.key(callee) ?? '';
                const isEmpty = (method === 'push' || method === 'unshift') && node.arguments.length === 0;
                return callee.type === 'MemberExpression' && MUTATORS.has(method) && !isEmpty && isOwned(program, callee.object) && { node, messageId: 'mutation', data: { method } };
            },
            AssignmentExpression: (node, program) =>
                program.has(
                    node.left,
                    (target) => isSlot(program, target),
                    (child) => isTarget(child.parent) && (child.parent.type !== 'AssignmentPattern' || child.parent.left === child) && (child.parent.type !== 'Property' || child.parent.value === child),
                ) && { node, messageId: 'indexed' },
            UpdateExpression: (node, program) => isSlot(program, node.argument) && { node, messageId: 'indexed' },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { statements };
