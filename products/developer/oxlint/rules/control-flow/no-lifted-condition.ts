import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFTED = { Effect: ['filterOrElse', 'filterOrFail', 'when'] };
const TESTED = { Array: ['filter'], Match: ['when'], Option: ['filter', 'liftPredicate'], Result: ['liftPredicate'] };
const PAIRED = { Match: ['when'], Result: ['liftPredicate'] };
const CONSTANT = { Function: ['constant', 'constFalse', 'constTrue'] };
const FILTER = new Set(['filter']);
const TEST = Nodes.precedence({ type: 'ConditionalExpression' }) + 1;

// --- [OPERATIONS] ----------------------------------------------------------------------

const ignoring = (sourceCode: SourceCode, test: ESTree.Node | undefined): { readonly condition: ESTree.Node | undefined } | undefined => {
    const isUnread = Nodes.isCallable(test) && Scopes.isUnread(sourceCode, test);
    const isConstant = Members.is(sourceCode, Nodes.head(test), CONSTANT);
    const constant = test?.type === 'CallExpression' ? test.arguments[0] : undefined;
    return isUnread || isConstant ? { condition: isUnread ? Nodes.returned(test) : constant } : undefined;
};

const target = (sourceCode: SourceCode, { node, subject }: { readonly node: ESTree.Node; readonly subject: ESTree.Node | undefined }): ESTree.Node | undefined => {
    const [first, only, ...rest] = Pipes.steps(sourceCode, node.parent);
    const lifted = first === subject && only === node && rest.length === 0 ? (node.parent ?? undefined) : undefined;
    return node.type === 'CallExpression' && node.arguments[0] === subject ? node : lifted;
};

const suggest = (sourceCode: SourceCode, node: ESTree.Node | undefined, replacement: string | undefined) =>
    node === undefined || replacement === undefined ? [] : [{ messageId: 'replace' as const, data: { replacement }, fix: Rule.replace(sourceCode, node, replacement) }];

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLiftedCondition = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a plain value lifted into an effect or `Option` only to be tested, and a predicate ignoring the value it tests',
    hasSuggestions: true,
    messages: {
        when: '`{{test}}` is a plain value lifted into an effect to be tested, choose between the effects with a ternary on it (`{{test}} ? effect : Effect.void`), and keep `Effect.when` for a condition that is itself an effect',
        filter: '`{{test}}` is a plain value lifted into an effect to be filtered, choose between the effects with a ternary on the predicate applied to it',
        ignored: 'The test never reads the value it is given, choose with a ternary over the test itself',
        replace: 'Replace with `{{replacement}}`',
    },
    check: {
        Program: (_, { sourceCode }) => [
            ...Members.uses(sourceCode, LIFTED).flatMap((member) => {
                const step = Pipes.applied(sourceCode, member);
                const isWhen = Members.is(sourceCode, member, { Effect: ['when'] });
                const effect = isWhen ? step?.rest[0] : step?.subject;
                const test = effect?.type === 'CallExpression' && Members.is(sourceCode, effect.callee, { Effect: ['succeed'] }) ? effect.arguments[0] : undefined;
                const place = step === undefined ? undefined : target(sourceCode, step);
                const isRun = isWhen && place?.parent?.type === 'YieldExpression' && place.parent.delegate && place.parent.parent.type === 'ExpressionStatement';
                const replacement = isRun && test !== undefined && step?.subject !== undefined && member.type === 'MemberExpression' ? `${Rule.operand(sourceCode, test, TEST)} ? ${Rule.operand(sourceCode, step.subject)} : ${sourceCode.getText(member.object)}.void` : undefined;
                return step === undefined || test === undefined ? [] : [{ node: step.node, messageId: isWhen ? 'when' : 'filter', data: { test: sourceCode.getText(test) }, suggest: suggest(sourceCode, place, replacement) }];
            }),
            ...Members.uses(sourceCode, TESTED).flatMap((member) => {
                const call = Nodes.call(member);
                const test = call?.arguments.at(Members.is(sourceCode, member, PAIRED) ? -2 : -1);
                const ignored = ignoring(sourceCode, test);
                const step = Pipes.applied(sourceCode, member);
                const place = step === undefined || step.subject === test ? undefined : target(sourceCode, step);
                const owner = Members.is(sourceCode, member, { Option: ['filter', 'liftPredicate'] }) && member.type === 'MemberExpression' ? sourceCode.getText(member.object) : undefined;
                const subject = step?.subject === undefined ? undefined : Rule.operand(sourceCode, step.subject);
                const kept = Members.is(sourceCode, member, { Option: ['filter'] }) ? subject : `${owner}.some(${subject})`;
                const replacement = ignored?.condition === undefined || owner === undefined || subject === undefined ? undefined : `${Rule.operand(sourceCode, ignored.condition, TEST)} ? ${kept} : ${owner}.none()`;
                return call === undefined || ignored === undefined ? [] : [{ node: call, messageId: 'ignored', suggest: suggest(sourceCode, place, replacement) }];
            }),
        ],
        CallExpression: (node, { sourceCode }) => (ignoring(sourceCode, Pipes.method(sourceCode, node, FILTER)?.rest[0]) === undefined ? [] : [{ node, messageId: 'ignored' }]),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLiftedCondition };
