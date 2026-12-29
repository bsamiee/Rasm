import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const CONSTRUCTORS = { Effect: ['all', 'fail', 'gen', 'promise', 'succeed', 'suspend', 'sync', 'try', 'tryPromise'] } satisfies Selector;
const RETURNS_EFFECT = { Layer: ['build', 'buildWithMemoMap', 'buildWithScope', 'forkMemoMap', 'launch'], Stream: /^(?:run[A-Z]\w*|mk(?:ArrayBuffer|String|Uint8Array)|run|to(?:AsyncIterableEffect|PubSub|PubSubTake|Pull|Queue|ReadableStreamEffect))$/v } satisfies Selector;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBuilt = (program: Program, input: Node, reader: ESTree.Node): boolean => {
    const { type, name, node } = program.definition(input) ?? {};
    const declaration = Node.constant(node);
    const origin = declaration?.init;
    const isConstructed = program.is(origin?.type === 'CallExpression' ? origin.callee : undefined, CONSTRUCTORS) || program.is(origin, { Effect: ['void'] });
    const block = declaration?.parent.parent;
    const enclosing = Node.closest(reader, (ancestor): ancestor is typeof ancestor => ancestor.parent === block || !Node.isOwn(ancestor));
    const isBefore = declaration?.id.type === 'Identifier' && Node.annotation(declaration.id) === undefined && block !== undefined && enclosing?.parent === block && Node.isOwn(enclosing) && declaration.range[1] <= enclosing.range[0];
    const isParameter = type === 'Parameter' && Node.isCallable(node) && node.body !== null && Node.contains(node.body, reader) && program.isFixed(input) && program.is(Node.typeName(Node.annotation(name)), { Effect: ['Effect'] });
    return (isConstructed && isBefore) || isParameter;
};

const readsGenerator = (program: Program, node: ESTree.Node): boolean => program.isSuspended(node) || program.has(node, (child) => child.type === 'MetaProperty' || (child.type === 'Identifier' && (child.name === 'arguments' || child.name === 'eval')));

// --- [COMPOSITION] ---------------------------------------------------------------------

const generators = defineRules(import.meta.url, {
    'no-projection-generator': {
        type: 'suggestion',
        description: 'Report an Effect generator that only projects the result of an already constructed Effect',
        messages: { project: { fix: 'Map the result with `Effect.map` directly' }, identity: { fix: 'Use the Effect directly to return its result' } },
        uses: { Effect: ['gen'] },
        member: (member, program) => {
            const node = Node.call(member);
            const generator = node?.arguments.length === 1 ? Node.as(node.arguments[0], 'FunctionExpression') : undefined;
            const isPlain = generator?.generator === true && !generator.async && generator.id === null && generator.params.length === 0 && (generator.returnType ?? null) === null;
            const [first, last, ...others] = isPlain ? (generator.body?.body ?? []) : [];
            const [binding, ...bindings] = first?.type === 'VariableDeclaration' && first.kind === 'const' ? first.declarations : [];
            const step = Node.as(binding?.init, 'YieldExpression');
            const result = others.length + bindings.length === 0 ? Node.as(last, 'ReturnStatement')?.argument : undefined;
            const isIdentity = result?.type === 'Identifier' && program.definition(result)?.node === binding;
            return (
                node !== undefined &&
                binding !== undefined &&
                result !== null &&
                result !== undefined &&
                step?.delegate === true &&
                step.argument?.type === 'Identifier' &&
                isBuilt(program, step.argument, node) &&
                !readsGenerator(program, binding.id) &&
                !readsGenerator(program, result) && { node, messageId: isIdentity ? 'identity' : 'project', captures: { $effect: step.argument, $binding: binding.id, $result: result }, to: isIdentity ? '$effect' : 'Effect.map($effect, ($binding) => $result)' }
            );
        },
    },
    'no-untraced-trailing-step': {
        type: 'problem',
        description: 'Report a trailing `Effect.fn` step returning no effect, which drops its span',
        messages: { untraced: '`{{step}}` returns a value outside `Effect`, so the span is dropped. Apply this step after the traced `Effect.fn` call.' },
        uses: { Effect: ['fn'] },
        member: (member, program) => {
            const call = Node.call(member);
            const step = Node.call(call)?.arguments.at(-1);
            const operation = program.construction(step)?.callee;
            const isNamed = typeof program.value(call?.arguments[0])?.value === 'string';
            return step !== undefined && isNamed && program.is(operation, { Layer: /./v, Stream: /./v }) && !program.is(operation, RETURNS_EFFECT) && { node: step, messageId: 'untraced', data: { step: program.source.getText(step) } };
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { generators };
