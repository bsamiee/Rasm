import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BINDINGS = new Set<string>(['FunctionName', 'Variable']);
const THUNKS = { Effect: ['callback', 'promise', 'sync', 'try', 'tryPromise'] };
const isTransfer = Nodes.is('AwaitExpression', 'BreakStatement', 'ContinueStatement', 'ReturnStatement', 'ThrowStatement', 'YieldExpression');
const isVoidType = Nodes.is('TSUndefinedKeyword', 'TSVoidKeyword');
const isHeader = Nodes.is('ForStatement', 'ForInStatement', 'ForOfStatement');
const isNamespace = Nodes.is('TSModuleDeclaration');
const procedures = new WeakMap<ESTree.Program, Map<ESTree.Node, boolean>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const noImperative = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report mutable bindings, loops, and statement branches, naming the expression member that replaces each',
    messages: {
        binding: 'Bind with `const` from one expression, state carried across steps is a fold, `Array.mapAccum`, or a `Ref`',
        loop: 'Name the loop by the member doing it: an `Array` or `Iterator` traversal, `Array.mapAccum`, `Effect.forEach`, or a `Stream`',
        value: 'Choose the value with a ternary, `Match`, or a table read by key, and continue a present or failed value with `Option` or `Result` combinators',
        effect: 'Choose the effect with a ternary between two effects (`test ? run : Effect.void`), `Effect.when` for a condition that is itself an effect, or `Effect.filterOrFail`, and continue a present or failed value with `Option` or `Result` combinators',
        traversal: 'Select independent items with `filter` or `Array.filterMap`. When decisions depend on earlier writes, sequence them in an `Effect.forEach`',
        host: 'A host procedure keeps one `if` with no `else` and no `return`, `throw`, `break`, `continue`, `await`, or `yield` in its body',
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
                        (Nodes.isCallable(owner) && owner.body?.type === 'BlockStatement' && !Nodes.has(sourceCode, owner.body, { matches: (held) => held.type === 'ReturnStatement' && held.argument !== null, enters: isBody }) && (isVoidType(owner.returnType?.typeAnnotation) || handed(sourceCode, owner, new Set()))),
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
            return isChained || isExempt ? [] : [{ node, messageId: kind }];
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImperative };
