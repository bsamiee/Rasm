import type { ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONSTRUCTORS = { Effect: ['all', 'fail', 'gen', 'promise', 'succeed', 'suspend', 'sync', 'try', 'tryPromise'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const noProjectionGenerator = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report an Effect generator that only projects the result of an already constructed Effect',
    messages: { project: 'Map the result with `Effect.map` directly', identity: 'Use the Effect directly to return its result' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['gen'] }).flatMap((member) => {
                const call = Nodes.call(member);
                const generator = call?.arguments.length === 1 ? call.arguments[0] : undefined;
                const body = generator?.type === 'FunctionExpression' && generator.generator && !generator.async && generator.id === null && generator.params.length === 0 && (generator.returnType ?? null) === null ? (generator.body?.body ?? []) : [];
                const [first, last] = body;
                const binding = first?.type === 'VariableDeclaration' && first.kind === 'const' && first.declarations.length === 1 ? first.declarations[0] : undefined;
                const step = binding?.init;
                const input = step?.type === 'YieldExpression' && step.delegate ? step.argument : null;
                const result = body.length === 2 && last?.type === 'ReturnStatement' ? last.argument : null;
                const variable = input?.type === 'Identifier' ? Scopes.resolve(sourceCode, input) : undefined;
                const definition = Scopes.definition(variable);
                const defined = definition?.node;
                const declaration = defined?.type === 'VariableDeclarator' && defined.id.type === 'Identifier' && (defined.id.typeAnnotation ?? null) === null && defined.parent.type === 'VariableDeclaration' && defined.parent.kind === 'const' ? defined.parent : undefined;
                const origin = defined?.type === 'VariableDeclarator' ? defined.init : undefined;
                const constructed = origin?.type === 'CallExpression' ? Members.is(sourceCode, origin.callee, CONSTRUCTORS) : Members.is(sourceCode, origin, { Effect: ['void'] });
                const sameBlock = call === undefined || declaration === undefined ? undefined : Nodes.closest(call, (ancestor): ancestor is typeof ancestor => ancestor.parent === declaration.parent || Nodes.isCallable(ancestor) || Nodes.isClass(ancestor));
                const initialized = constructed && declaration !== undefined && sameBlock?.parent === declaration.parent && !Nodes.isCallable(sameBlock) && !Nodes.isClass(sameBlock) && declaration.range[1] <= sameBlock.range[0];
                const annotation = definition?.type === 'Parameter' ? definition.name.typeAnnotation?.typeAnnotation : undefined;
                const parameter =
                    annotation?.type === 'TSTypeReference' && Members.is(sourceCode, annotation.typeName, { Effect: ['Effect'] }) && Nodes.isCallable(defined) && defined.body !== null && call !== undefined && Nodes.contains(defined.body, call) && variable?.references.every((reference) => !reference.isWrite()) === true;
                const readsGenerator = (node: ESTree.Node) => Nodes.isSuspended(sourceCode, node) || Nodes.has(sourceCode, node, { matches: (held) => held.type === 'MetaProperty' || (held.type === 'Identifier' && ['arguments', 'eval'].includes(held.name)) });
                return call !== undefined && (initialized || parameter) && result !== null && binding !== undefined && !readsGenerator(binding.id) && !readsGenerator(result)
                    ? [{ node: call, messageId: result.type === 'Identifier' && Scopes.definition(Scopes.resolve(sourceCode, result))?.node === binding ? 'identity' : 'project' }]
                    : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noProjectionGenerator };
