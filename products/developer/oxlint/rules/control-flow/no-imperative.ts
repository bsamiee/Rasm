import { defineRule, type ESTree, type SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRANSFERS = new Set<ESTree.Node['type']>(['AwaitExpression', 'BreakStatement', 'ContinueStatement', 'ReturnStatement', 'ThrowStatement', 'YieldExpression']);
const VOID = new Set<string>(['TSUndefinedKeyword', 'TSVoidKeyword']);
const BINDINGS = new Set<string>(['FunctionName', 'Variable']);
const THUNKS = { Effect: ['callback', 'promise', 'sync', 'try', 'tryPromise'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBody = (child: ESTree.Node): boolean => !Nodes.isCallable(child);

const isVoid = (annotation: ESTree.TSTypeAnnotation | null | undefined): boolean => {
    const type = annotation?.typeAnnotation;
    return type?.type === 'TSFunctionType' && VOID.has(type.returnType.typeAnnotation.type);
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
    const callee = call?.callee.type === 'CallExpression' ? call.callee.callee : call?.callee;
    const table = parent?.type === 'Property' && parent.value === node && parent.parent.type === 'ObjectExpression' ? parent.parent : undefined;
    const returner = parent?.type === 'ReturnStatement' ? Nodes.closest(parent, Nodes.isCallable) : undefined;
    const invoked = parent?.type === 'CallExpression' && parent.callee === node ? parent : undefined;
    const member = (parent?.type === 'MethodDefinition' || parent?.type === 'PropertyDefinition') && parent.value === node ? parent : undefined;
    const declarator = parent?.type === 'VariableDeclarator' && parent.init === node ? parent : undefined;
    const bound = declarator ?? (node.type === 'FunctionDeclaration' ? node : undefined);
    const keyed = member === undefined || isProtocol(member) ? undefined : member;
    const isKey = (held: ESTree.Node | null): held is ESTree.MemberExpression =>
        keyed !== undefined && held?.type === 'MemberExpression' && !held.computed && !keyed.computed && held.property.type === keyed.key.type && 'name' in held.property && 'name' in keyed.key && held.property.name === keyed.key.name;
    const holder = keyed?.parent.parent;
    const uses = [
        ...(bound === undefined ? [] : sourceCode.getDeclaredVariables(bound).filter(({ defs }) => defs.some(({ type }) => BINDINGS.has(type)))).flatMap(Scopes.reads),
        ...(Nodes.isClass(holder) ? sourceCode.getDeclaredVariables(holder).flatMap(Scopes.reads).flatMap((read) => (isKey(read.parent) ? [read.parent] : [])) : []),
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

const noImperative = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report mutable bindings, loops, and statement branches, naming the expression member that replaces each', recommended: 'recommended' },
        messages: {
            binding: 'Bind with `const` from one expression, state carried across steps is a fold, `Array.mapAccum`, or a `Ref`',
            loop: 'Name the loop by the member doing it: an `Array` or `Iterator` traversal, `Array.mapAccum`, `Effect.forEach`, or a `Stream`',
            value: 'Choose the value with a ternary, `Match`, or a table read by key, and continue a present or failed value with `Option` or `Result` combinators',
            effect: 'Choose the effect with a ternary between two effects (`test ? run : Effect.void`), `Effect.when` for a condition that is itself an effect, or `Effect.filterOrFail`, and continue a present or failed value with `Option` or `Result` combinators',
            traversal: 'Select the items with `filter` or `Array.filterMap` before the traversal, so its callback runs on every item it is given',
            host: 'A host procedure keeps one `if` with no `else` and no `return`, `throw`, `break`, `continue`, `await`, or `yield` in its body',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const procedures = new Map<ESTree.Node, boolean>();
        const loop = (node: ESTree.Node) => context.report({ node, messageId: 'loop' });
        return {
            VariableDeclaration: (node) => {
                if ((node.kind === 'let' || node.kind === 'var') && node.declare !== true && Nodes.closest(node, (ancestor) => ancestor.type === 'TSModuleDeclaration')?.declare !== true) {
                    context.report({ node, messageId: 'binding' });
                }
            },
            IfStatement: (node) => {
                const owner = sourceCode.getScope(node).variableScope.block;
                const [only, ...rest] = node.consequent.type === 'BlockStatement' ? node.consequent.body : [node.consequent];
                const isGuard = node.alternate === null && only?.type === 'ThrowStatement' && rest.length === 0 && !Members.imported(sourceCode);
                const isEffect = Nodes.has(sourceCode, node, { matches: (held) => (held.type === 'YieldExpression' && held.delegate) || (held.type === 'CallExpression' && Members.carrier(sourceCode, held.callee) !== undefined), enters: isBody });
                const isTraversal = owner.parent?.type === 'CallExpression' && owner.parent.arguments.some((argument) => argument === owner) && Nodes.key(owner.parent.callee) === 'forEach';
                const isProcedure = procedures.getOrInsertComputed(
                    owner,
                    () =>
                        owner.type === 'Program' ||
                        (Nodes.isCallable(owner) &&
                            owner.body?.type === 'BlockStatement' &&
                            !Nodes.has(sourceCode, owner.body, { matches: (held) => held.type === 'ReturnStatement' && held.argument !== null, enters: isBody }) &&
                            (VOID.has(owner.returnType?.typeAnnotation.type ?? '') || handed(sourceCode, owner, new Set()))),
                );
                const kind = ([[isEffect, 'effect'], [isTraversal, 'traversal'], [isProcedure, 'host']] as const).find(([held]) => held)?.[1] ?? 'value';
                const isChained = node.parent.type === 'IfStatement' && node.parent.alternate === node;
                const isExempt = isGuard || (kind === 'host' && node.alternate === null && !Nodes.has(sourceCode, node.consequent, { matches: ({ type }) => TRANSFERS.has(type), enters: isBody }));
                if (!isChained && !isExempt) {
                    context.report({ node, messageId: kind });
                }
            },
            ForStatement: loop,
            ForInStatement: loop,
            ForOfStatement: loop,
            WhileStatement: loop,
            DoWhileStatement: loop,
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImperative };
