import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferEffectFn = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Define a traced generator function with Effect.fn',
    messages: { span: 'Use Effect.fn with this span name and retain any scoped lifetime and span attributes' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['gen'] }).flatMap((member) => {
                const start = Nodes.call(member);
                const body = start?.arguments.length === 1 ? start.arguments[0] : undefined;
                const steps = Pipes.steps(sourceCode, start?.parent.type === 'MemberExpression' ? start.parent.parent : start?.parent);
                const terminal = steps.at(-1);
                const piped = start !== undefined && steps[0] === start && terminal?.type === 'CallExpression' && steps.slice(1, -1).every((stage) => Members.isCore(sourceCode, Nodes.head(stage), { Effect: /./u }));
                const direct = start === undefined ? undefined : Pipes.next(sourceCode, start);
                const span = piped ? { node: terminal, callee: terminal.callee, rest: terminal.arguments } : direct;
                const [name, options] = span?.rest ?? [];
                const canMove = options === undefined || (options.type === 'ObjectExpression' && options.properties.every((item) => Nodes.key(item) === 'attributes'));
                const owner = span === undefined ? undefined : Nodes.closest(span.node, Nodes.isCallable);
                const result = Nodes.returned(owner);
                return start !== undefined &&
                    Members.isCore(sourceCode, member, { Effect: ['gen'] }) &&
                    body?.type === 'FunctionExpression' &&
                    body.generator &&
                    body.params.length === 0 &&
                    canMove &&
                    span !== undefined &&
                    Members.isCore(sourceCode, span.callee, { Effect: ['withSpan'] }) &&
                    name?.type === 'Literal' &&
                    typeof name.value === 'string' &&
                    owner?.async === false &&
                    !owner.generator &&
                    result !== undefined &&
                    Nodes.unwrap(result) === Pipes.result(sourceCode, span.node)
                    ? [{ node: start, messageId: 'span' }]
                    : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferEffectFn };
