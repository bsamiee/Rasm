import type { ESTree, FixFn, SourceCode } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALLBACKS = { Array: ['forEach', 'map', 'match'], Iterable: ['forEach'], Option: ['flatMap', 'map', 'match', 'tap'], Result: ['flatMap', 'map', 'match', 'tap'], UndefinedOr: ['map', 'match'] };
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
const BINDINGS = new Set<string>(['FunctionName', 'Variable']);
const THUNKS = { Effect: ['callback', 'promise', 'sync', 'try', 'tryPromise'] };
const isTransfer = Nodes.is('AwaitExpression', 'BreakStatement', 'ContinueStatement', 'ReturnStatement', 'ThrowStatement', 'YieldExpression');
const isVoidType = Nodes.is('TSUndefinedKeyword', 'TSVoidKeyword');
const isHeader = Nodes.is('ForStatement', 'ForInStatement', 'ForOfStatement');
const isNamespace = Nodes.is('TSModuleDeclaration');
const procedures = new WeakMap<ESTree.Program, Map<ESTree.Node, boolean>>();
const MUTATORS = new Set(['copyWithin', 'fill', 'pop', 'push', 'reverse', 'shift', 'sort', 'splice', 'unshift']);
const REDUCE = { Array: ['reduce', 'reduceRight'] };
const NATIVE_REDUCE = new Set(['reduce', 'reduceRight']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const outcome = (sourceCode: SourceCode, arm: ESTree.Node | null | undefined): 'effect' | 'value' | undefined => {
    const origin = Scopes.origin(sourceCode, arm);
    const binding = origin?.type === 'Identifier' ? Scopes.resolve(sourceCode, origin) : undefined;
    const definition = binding?.references.every((reference) => !reference.isWrite()) === true ? Scopes.definition(binding)?.node : undefined;
    const callable = definition?.type === 'FunctionDeclaration' ? definition : origin;
    const captures = callable?.type === 'CallExpression' && Members.isCore(sourceCode, callable.callee, { Function: ['constant'] });
    const returned = Nodes.returned(callable) ?? (captures ? callable.arguments[0] : undefined);
    const parameter = returned?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, returned)) : undefined;
    const synchronous = Nodes.isCallable(callable) && !callable.async && !callable.generator;
    const bare = synchronous && callable.params.every(({ type }) => type === 'Identifier');
    const returnsEffect = (result: ESTree.Node): boolean =>
        Nodes.has(sourceCode, Nodes.unwrap(result), {
            matches: (value) => {
                const call = value.type === 'CallExpression' ? value : undefined;
                const last = Pipes.steps(sourceCode, value).at(-1);
                const composed = call !== undefined && (call.arguments.length > 1 || call.callee.type === 'CallExpression') && Members.isCore(sourceCode, Nodes.head(call), COMPOSED);
                return Members.isCore(sourceCode, value, SUSPENDED) || Members.isCore(sourceCode, call?.callee, LAZY) || Members.isCore(sourceCode, call?.callee, UNARY) || composed || Members.isCore(sourceCode, last, UNARY) || (last?.type === 'CallExpression' && Members.isCore(sourceCode, last.callee, COMPOSED));
            },
            enters: (child) => (child.parent?.type === 'ConditionalExpression' && child.parent.test !== child) || (child.parent?.type === 'SequenceExpression' && child.parent.expressions.at(-1) === child) || (child.parent !== null && Nodes.unwrap(child.parent) === child),
        });
    const body = synchronous ? callable.body : undefined;
    const lazy =
        ((synchronous || captures) && returned !== undefined && returnsEffect(returned)) ||
        (returned === undefined &&
            body?.type === 'BlockStatement' &&
            Nodes.has(sourceCode, body, {
                matches: (child) => child.type === 'ReturnStatement' && child.argument !== null && returnsEffect(child.argument),
                enters: (child) => !Nodes.isCallable(child) && !Nodes.isClass(child) && (child.type !== 'TryStatement' || child.finalizer === null),
            }));
    const effect = Members.isCore(sourceCode, callable, LAZY) || lazy ? 'effect' : undefined;
    const pure =
        Members.isCore(sourceCode, callable, PURE) ||
        captures ||
        (bare && (returned?.type === 'Literal' || (returned !== undefined && Scopes.isGlobal(sourceCode, returned, 'undefined')) || (parameter?.type === 'Parameter' && parameter.node === callable) || (callable.body?.type === 'BlockStatement' && callable.body.body.length === 0)));
    return effect ?? (pure ? 'value' : undefined);
};

const discarded = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const output = Pipes.result(sourceCode, node);
    const { parent } = output;
    return (
        parent?.type === 'ExpressionStatement' ||
        (parent?.type === 'UnaryExpression' && parent.operator === 'void') ||
        (parent?.type === 'SequenceExpression' && (parent.expressions.at(-1) !== output || discarded(sourceCode, parent))) ||
        (parent !== null && Nodes.unwrap(parent) === output && discarded(sourceCode, parent))
    );
};
const isBody = (child: ESTree.Node): boolean => !Nodes.isCallable(child);

const isVoid = (annotation: ESTree.TSTypeAnnotation | null | undefined): boolean => {
    const type = annotation?.typeAnnotation;
    return type?.type === 'TSFunctionType' && isVoidType(type.returnType.typeAnnotation);
};

const isProtocol = (member: ESTree.MethodDefinition | ESTree.PropertyDefinition): boolean => {
    const owner = member.parent.parent;
    return !member.static && member.key.type !== 'PrivateIdentifier' && Nodes.isClass(owner) && (member.computed || owner.superClass !== null || (owner.implements ?? []).length > 0);
};

const handed = (sourceCode: SourceCode, node: ESTree.Node, seen: ReadonlySet<ESTree.Node>): boolean => {
    const { parent } = node;
    const within = new Set([...seen, node]);
    const isHanded = (next: ESTree.Node | null | undefined): boolean => next !== null && next !== undefined && !within.has(next) && handed(sourceCode, next, within);
    const call = (parent?.type === 'CallExpression' || parent?.type === 'NewExpression') && parent.arguments.some((argument) => argument === node) ? parent : undefined;
    const callee = Nodes.head(call?.callee);
    const table = parent?.type === 'Property' && parent.value === node && parent.parent.type === 'ObjectExpression' ? parent.parent : undefined;
    const returner = parent?.type === 'ReturnStatement' ? Nodes.closest(parent, Nodes.isCallable) : undefined;
    const invoked = Nodes.call(node);
    const member = (parent?.type === 'MethodDefinition' || parent?.type === 'PropertyDefinition') && parent.value === node ? parent : undefined;
    const declarator = parent?.type === 'VariableDeclarator' && parent.init === node ? parent : undefined;
    const bound = declarator ?? (node.type === 'FunctionDeclaration' ? node : undefined);
    const keyed = member === undefined || isProtocol(member) ? undefined : member;
    const isKey = (held: ESTree.Node | null): held is ESTree.MemberExpression => keyed !== undefined && held?.type === 'MemberExpression' && !held.computed && !keyed.computed && held.property.type === keyed.key.type && 'name' in held.property && 'name' in keyed.key && held.property.name === keyed.key.name;
    const holder = keyed?.parent.parent;
    const uses = [
        ...(bound === undefined ? [] : sourceCode.getDeclaredVariables(bound).filter(({ defs }) => defs.some(({ type }) => BINDINGS.has(type)))).flatMap(Scopes.reads),
        ...(Nodes.isClass(holder)
            ? sourceCode
                  .getDeclaredVariables(holder)
                  .flatMap(Scopes.reads)
                  .flatMap((read) => (isKey(read.parent) ? [read.parent] : []))
            : []),
        ...(keyed === undefined ? [] : Nodes.all(sourceCode, keyed.parent, { matches: (held) => isKey(held) && held.object.type === 'ThisExpression' })),
    ];
    return (
        (callee !== undefined && (Members.is(sourceCode, callee, THUNKS) || Members.of(sourceCode, callee) === undefined)) ||
        (parent?.type === 'AssignmentExpression' && parent.right === node && parent.left.type === 'MemberExpression') ||
        (member !== undefined && (isProtocol(member) || (member.type === 'PropertyDefinition' && isVoid(member.typeAnnotation)))) ||
        isVoid(declarator?.id.typeAnnotation) ||
        invoked?.parent.type === 'ExpressionStatement' ||
        (invoked !== undefined && Nodes.isCallable(invoked.parent) && invoked.parent.body === invoked && isHanded(invoked.parent)) ||
        isHanded(table) ||
        isHanded(returner ?? (Nodes.isCallable(parent) && parent.body === node ? parent : undefined)) ||
        (uses.length > 0 && uses.every(isHanded))
    );
};
const owned = (sourceCode: SourceCode, value: ESTree.Node): boolean => {
    const held = Scopes.origin(sourceCode, value) ?? Nodes.unwrap(value);
    const variable = Scopes.resolve(sourceCode, held);
    const definition = Scopes.definition(variable);
    const functionNode = definition?.type === 'Parameter' ? definition.node : undefined;
    const reducer = Nodes.isCallable(functionNode) && functionNode.params[0] === definition?.name && functionNode.parent.type === 'CallExpression' ? functionNode : undefined;
    const call = reducer?.parent;
    const effect = call?.type === 'CallExpression' && Members.is(sourceCode, call.callee, REDUCE) ? Pipes.applied(sourceCode, call.callee) : undefined;
    const native = call?.type === 'CallExpression' && call.arguments[0] === reducer && call.callee.type === 'MemberExpression' && NATIVE_REDUCE.has(Nodes.key(call.callee) ?? '') && Scopes.array(sourceCode, call.callee.object);
    const effectSeed = effect?.subject !== undefined && effect.rest[1] === reducer ? effect.rest[0] : undefined;
    const seed = effectSeed ?? (native ? call.arguments[1] : undefined);
    const endings =
        reducer?.body === null || reducer?.body === undefined
            ? []
            : Nodes.all(sourceCode, reducer.body, {
                  matches: (node) => node.type === 'ReturnStatement',
                  enters: (node) => !Nodes.isCallable(node) && !Nodes.isClass(node),
              });
    const keepsSeed = seed?.type === 'ArrayExpression' && variable?.references.every((reference) => !reference.isWrite()) === true && endings.length > 0 && endings.every((node) => node.type === 'ReturnStatement' && node.argument !== null && Scopes.resolve(sourceCode, node.argument) === variable);
    return Nodes.unwrap(value).type === 'Identifier' && (Scopes.array(sourceCode, value, 'fresh') || keepsSeed);
};

const indexed = (sourceCode: SourceCode, target: ESTree.Node): boolean => {
    const key = target.type === 'MemberExpression' ? Scopes.key(sourceCode, target) : undefined;
    const index = typeof key === 'string' ? Number(key) : Number.NaN;
    return target.type === 'MemberExpression' && (key === 'length' || (key === String(index) && Number.isInteger(index) && index >= 0 && index < 2 ** 32 - 1)) && owned(sourceCode, target.object);
};

const writesIndex = (sourceCode: SourceCode, target: ESTree.Node | null): boolean => {
    const node = target === null ? undefined : Nodes.unwrap(target);
    return (
        (node !== undefined && indexed(sourceCode, node)) ||
        (node?.type === 'ArrayPattern' && node.elements.some((part) => writesIndex(sourceCode, part))) ||
        (node?.type === 'ObjectPattern' && node.properties.some((part) => writesIndex(sourceCode, part))) ||
        (node?.type === 'Property' && writesIndex(sourceCode, node.value)) ||
        (node?.type === 'AssignmentPattern' && writesIndex(sourceCode, node.left)) ||
        (node?.type === 'RestElement' && writesIndex(sourceCode, node.argument))
    );
};

const settled = (node: ESTree.Statement | undefined | null) => {
    const only = node?.type === 'BlockStatement' && node.body.length === 1 ? node.body[0] : node;
    const step = only?.type === 'ExpressionStatement' && only.expression.type === 'YieldExpression' && only.expression.delegate ? only.expression.argument : undefined;
    const value = only?.type === 'ReturnStatement' ? only.argument : step;
    return value === null || value === undefined || value.type === 'ConditionalExpression' ? undefined : { prefix: step === undefined ? 'return' : 'yield*', value };
};

const ternary = (sourceCode: SourceCode, node: ESTree.IfStatement): FixFn | undefined => {
    const then = settled(node.consequent);
    const { parent } = node;
    const next = node.alternate === null && then?.prefix === 'return' && parent.type === 'BlockStatement' ? parent.body[parent.body.indexOf(node) + 1] : undefined;
    const runner = Nodes.closest(node, Nodes.isCallable)?.parent;
    const skips = node.alternate === null && then?.prefix === 'yield*' && Members.isCore(sourceCode, Nodes.head(runner), { Effect: ['fn', 'fnUntraced', 'gen'] });
    const otherwise = settled(node.alternate ?? (next?.type === 'ReturnStatement' ? next : undefined));
    const isWhole = next === undefined || (sourceCode.getCommentsBefore(next).length === 0 && sourceCode.getCommentsInside(next).length === 0);
    const captures = { $test: node.test, ...(then !== undefined && { $then: then.value }), ...(otherwise !== undefined && { $else: otherwise.value }) };
    const chosen = then === undefined || !isWhole || (!skips && otherwise?.prefix !== then.prefix) ? undefined : Edits.to(sourceCode, node, skips ? '$test ? $then : Effect.void' : '$test ? $then : $else', captures, (text) => `${then.prefix} ${text};`);
    return chosen === undefined
        ? undefined
        : (fixer) => {
              const edits = chosen(fixer);
              return Array.isArray(edits) && next !== undefined ? [...edits, fixer.removeRange([node.range[1], next.range[1]])] : edits;
          };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const statements = Rule.family(import.meta.url, {
    'no-discarded-branch': {
        type: 'problem',
        description: 'Report a synchronous callback whose computed value or lazy effect is discarded',
        messages: {
            effect: 'This callback discards an unevaluated Effect. Compose the returned effects or sequence the work with `Effect.forEach`',
            value: 'This computation discards every branch value. Remove the unused projection and preserve any eager input evaluation',
        },
        uses: CALLBACKS,
        member: (member, { sourceCode }) => {
            const step = Pipes.applied(sourceCode, member);
            const declared = Members.of(sourceCode, member);
            const dropped = step !== undefined && discarded(sourceCode, step.node);
            const tap = declared?.name === 'tap' || declared?.name === 'forEach';
            const handlers = declared?.name === 'match' ? BRANCHES.get(declared.module)?.map((name) => Scopes.property(sourceCode, step?.rest[0], name)) : [step?.rest[0]];
            const outputs = step?.rest.length === 1 && (dropped || tap) && Members.isCore(sourceCode, member, CALLBACKS) ? handlers?.map((arm) => outcome(sourceCode, arm)) : undefined;
            const effect = outputs?.includes('effect') === true ? 'effect' : undefined;
            const messageId = effect ?? (dropped && outputs?.every((each) => each === 'value') === true ? 'value' : undefined);
            return step !== undefined && messageId !== undefined ? [{ node: step.node, messageId }] : [];
        },
        check: {
            CallExpression: (node, { sourceCode }) => {
                const {
                    callee,
                    arguments: [callback],
                } = node;
                return callee.type === 'MemberExpression' && Nodes.key(callee) === 'forEach' && !Members.is(sourceCode, callee, CALLBACKS) && Scopes.array(sourceCode, callee.object) && outcome(sourceCode, callback) === 'effect' ? [{ node, messageId: 'effect' }] : [];
            },
        },
    },
    'no-immediately-invoked-function': {
        type: 'suggestion',
        description: 'Report a function called where it is written',
        messages: { invoked: { fix: 'The function runs where it is written, bind its steps in the enclosing body' } },
        check: {
            CallExpression: (node, { sourceCode }) => {
                const called = Nodes.unwrap(node.callee);
                const body = Nodes.isCallable(called) && !called.async && !called.generator && !node.optional ? (called.body ?? undefined) : undefined;
                const last = body?.type === 'BlockStatement' ? body.body.at(-1) : undefined;
                const hasOwnScope =
                    body?.type === 'BlockStatement' &&
                    Nodes.has(sourceCode, body, {
                        matches: (local) => (local.type === 'ReturnStatement' && local !== last) || (local.type === 'VariableDeclaration' && (local.kind === 'using' || local.kind === 'await using')),
                        enters: (child) => !Nodes.isCallable(child) && !Nodes.isClass(child),
                    });
                const ownsInvocation =
                    body !== undefined &&
                    called.type === 'FunctionExpression' &&
                    (sourceCode.getDeclaredVariables(called).some(({ defs, references }) => references.length > 0 && defs.some(({ type }) => type === 'FunctionName')) ||
                        Nodes.has(sourceCode, body, {
                            matches: (local) => local.type === 'ThisExpression' || (local.type === 'Identifier' && local.name === 'arguments') || (local.type === 'MetaProperty' && local.meta.name === 'new'),
                            enters: (child) => (!Nodes.isCallable(child) || child.type === 'ArrowFunctionExpression') && !Nodes.isClass(child),
                        }));
                const { parent } = node;
                const declaration = parent.type === 'VariableDeclarator' && parent.init === node && parent.parent.type === 'VariableDeclaration' && parent.parent.declarations.length === 1 ? parent.parent : undefined;
                const statement = parent.type === 'ExpressionStatement' || parent.type === 'ReturnStatement' ? parent : declaration;
                const owner = statement?.parent.type === 'ExportNamedDeclaration' ? statement.parent.parent : statement?.parent;
                const canBind = owner?.type === 'BlockStatement' || owner?.type === 'Program' || owner?.type === 'StaticBlock';
                const expression = Nodes.returned(called);
                const substitute = expression !== undefined && node.arguments.length === 0 && Nodes.isCallable(called) && called.params.length === 0;
                const directEval =
                    body !== undefined &&
                    Nodes.has(sourceCode, body, {
                        matches: (local) => local.type === 'CallExpression' && Scopes.isGlobal(sourceCode, local.callee, 'eval'),
                        enters: (child) => !Nodes.isCallable(child) && !Nodes.isClass(child),
                    });
                return body !== undefined && !hasOwnScope && !ownsInvocation && !directEval && (substitute || canBind) ? [{ node, messageId: 'invoked', to: substitute ? Edits.to(sourceCode, node, '$value', { $value: expression }) : undefined }] : [];
            },
        },
    },
    'no-imperative': {
        type: 'suggestion',
        description: 'Report mutable bindings, loops, and statement branches, naming the expression member that replaces each',
        messages: {
            binding: 'Bind with `const` from one expression, state carried across steps is a fold, `Array.mapAccum`, or a `Ref`',
            loop: 'Name the loop by the member doing it: an `Array` or `Iterator` traversal, `Array.mapAccum`, `Effect.forEach`, or a `Stream`',
            value: { fix: 'Choose the value with a ternary, `Match`, or a table read by key, and continue a present or failed value with `Option` or `Result` combinators' },
            effect: { fix: 'Choose the effect with a ternary between two effects (`test ? run : Effect.void`), `Effect.when` for a condition that is itself an effect, or `Effect.filterOrFail`, and continue a present or failed value with `Option` or `Result` combinators' },
            traversal: 'Select independent items with `filter` or `Array.filterMap`. When decisions depend on earlier writes, sequence them in an `Effect.forEach`',
            host: { fix: 'A host procedure keeps one `if` with no `else` and no `return`, `throw`, `break`, `continue`, `await`, or `yield` in its body' },
        },
        check: {
            VariableDeclaration: (node) => ((node.kind === 'let' || node.kind === 'var') && !isHeader(node.parent) && node.declare !== true && Nodes.closest(node, isNamespace)?.declare !== true ? [{ node, messageId: 'binding' }] : []),
            IfStatement: (node, { sourceCode }) => {
                const owner = sourceCode.getScope(node).variableScope.block;
                const [only, ...rest] = node.consequent.type === 'BlockStatement' ? node.consequent.body : [node.consequent];
                const isGuard = node.alternate === null && only?.type === 'ThrowStatement' && rest.length === 0 && !Members.imported(sourceCode);
                const isEffect = Nodes.has(sourceCode, node, {
                    matches: (held) => (held.type === 'YieldExpression' && held.delegate) || (held.type === 'CallExpression' && Members.carrier(sourceCode, held.callee)?.name.endsWith('Unsafe') === false),
                    enters: isBody,
                });
                const consumer = owner.parent?.type === 'CallExpression' && owner.parent.arguments.some((argument) => argument === owner) ? owner.parent.callee : undefined;
                const isTraversal = Members.is(sourceCode, consumer, { Array: ['forEach'] }) || (consumer?.type === 'MemberExpression' && Nodes.key(consumer) === 'forEach' && Scopes.array(sourceCode, consumer.object));
                const isProcedure = procedures
                    .getOrInsertComputed(sourceCode.ast, () => new Map())
                    .getOrInsertComputed(
                        owner,
                        () =>
                            owner.type === 'Program' ||
                            (Nodes.isCallable(owner) &&
                                owner.body?.type === 'BlockStatement' &&
                                !Nodes.has(sourceCode, owner.body, { matches: (held) => held.type === 'ReturnStatement' && held.argument !== null, enters: isBody }) &&
                                (isVoidType(owner.returnType?.typeAnnotation) || handed(sourceCode, owner, new Set()))),
                    );
                const kind =
                    (
                        [
                            [isEffect, 'effect'],
                            [isTraversal, 'traversal'],
                            [isProcedure, 'host'],
                        ] as const
                    ).find(([held]) => held)?.[1] ?? 'value';
                const isChained = node.parent.type === 'IfStatement' && node.parent.alternate === node;
                const isExempt = isGuard || ((kind === 'host' || Nodes.isMainGuard(node)) && node.alternate === null && !Nodes.has(sourceCode, node.consequent, { matches: isTransfer, enters: isBody }));
                return isChained || isExempt ? [] : [{ node, messageId: kind, to: kind === 'traversal' ? undefined : ternary(sourceCode, node) }];
            },
            SwitchStatement: (node) =>
                node.cases.length > 1 && node.cases.some(({ test }) => test === null) && node.cases.every(({ test, consequent }) => (test === null || test.type === 'Literal') && (consequent.length === 0 || (consequent.length === 1 && consequent[0]?.type === 'ReturnStatement' && consequent[0].argument !== null)))
                    ? [{ node, messageId: 'value' }]
                    : [],
            ForStatement: (node, { sourceCode }) => {
                const { init, test, update, body } = node;
                const counter = init?.type === 'VariableDeclaration' && init.kind === 'let' && init.declarations.length === 1 ? init.declarations[0] : undefined;
                const step = (update?.type === 'UpdateExpression' && update.operator === '++' ? update.argument : undefined) ?? (update?.type === 'AssignmentExpression' && update.operator === '+=' && Nodes.isLiteral(update.right, 1) ? update.left : undefined);
                const [only, ...others] = body.type === 'BlockStatement' ? body.body : [body];
                const expression = only?.type === 'ExpressionStatement' && others.length === 0 ? only.expression : undefined;
                const call = expression?.type === 'AwaitExpression' ? expression.argument : expression;
                const parameter = (value: ESTree.Node): boolean => {
                    const definition = Scopes.definition(Scopes.resolve(sourceCode, value));
                    return definition?.type === 'Parameter' && definition.node === sourceCode.getScope(node).variableScope.block;
                };
                const repeat =
                    counter?.id.type === 'Identifier' &&
                    counter.init?.type === 'Literal' &&
                    typeof counter.init.value === 'number' &&
                    step?.type === 'Identifier' &&
                    step.name === counter.id.name &&
                    test?.type === 'BinaryExpression' &&
                    test.operator === '<' &&
                    test.left.type === 'Identifier' &&
                    test.left.name === counter.id.name &&
                    parameter(test.right) &&
                    call?.type === 'CallExpression' &&
                    call.arguments.length === 0 &&
                    !call.optional &&
                    parameter(call.callee);
                return repeat ? [] : [{ node, messageId: 'loop' }];
            },
            'DoWhileStatement, ForInStatement, ForOfStatement, WhileStatement': (node) => [{ node, messageId: 'loop' }],
        },
    },
    'no-local-array-mutation': {
        type: 'suggestion',
        description: 'Report in-place mutation of a locally built array',
        messages: {
            mutation: '`.{{method}}()` mutates a local array in place. Build its final contents with `Array` transforms, `toSorted`/`toReversed`/`toSpliced`, or a collection builder',
            indexed: 'This write mutates a local array slot or length. Compute its final elements with a traversal',
        },
        check: {
            CallExpression: (node, { sourceCode }) => {
                const { callee } = node;
                const method = Scopes.key(sourceCode, callee);
                const receiver = method !== undefined && MUTATORS.has(method) && callee.type === 'MemberExpression' ? callee.object : undefined;
                const empty = (method === 'push' || method === 'unshift') && node.arguments.length === 0;
                return method !== undefined && receiver !== undefined && !empty && owned(sourceCode, receiver) ? [{ node, messageId: 'mutation', data: { method } }] : [];
            },
            AssignmentExpression: (node, { sourceCode }) => (writesIndex(sourceCode, node.left) ? [{ node, messageId: 'indexed' }] : []),
            UpdateExpression: (node, { sourceCode }) => (indexed(sourceCode, node.argument) ? [{ node, messageId: 'indexed' }] : []),
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { statements };
