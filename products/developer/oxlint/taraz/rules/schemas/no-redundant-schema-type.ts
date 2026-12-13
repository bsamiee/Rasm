import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STEPS = { Schema: ['annotate', 'check', 'encodeKeys', 'mapFields'] };
const CHAINED = new Set(STEPS.Schema);
const STRUCTS = { Schema: ['Struct', 'StructWithRest', 'TaggedStruct'] };
const OPAQUE = { Schema: ['Opaque'] };
const RECURSIVE = { Schema: ['suspend'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isStep = (sourceCode: SourceCode, node: ESTree.Node): boolean => node.type === 'CallExpression' && Members.is(sourceCode, node.callee, STEPS);

const whole = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node => {
    const { parent } = node;
    const call = parent?.type === 'CallExpression' ? parent : Nodes.call(parent);
    const [subject, ...rest] = Pipes.steps(sourceCode, call);
    const isPiped = subject === node && rest.every((step) => isStep(sourceCode, step));
    const isChained = call !== undefined && Pipes.method(sourceCode, call, CHAINED)?.subject === node;
    const isApplied = call?.arguments[0] === node && isStep(sourceCode, call);
    return call !== undefined && (isPiped || isChained || isApplied) ? whole(sourceCode, call) : node;
};

const queried = (node: ESTree.Node, [key, ...rest]: readonly string[]): readonly ESTree.Node[] => {
    const { parent } = node;
    const isQualified = parent?.type === 'TSQualifiedName' && parent.left === node && parent.right.name === key;
    const isTyped = key === undefined && parent?.type === 'TSTypeQuery' && parent.parent.type === 'TSTypeAliasDeclaration';
    return [...(isTyped ? [node] : []), ...(isQualified ? queried(parent, rest) : [])];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRedundantSchemaType = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a duplicate schema type or a class that only forwards a struct to its owner',
    messages: {
        paired: 'Derive the type from `{{name}}.Type` at its use, or give the schema and type one declaration',
        forwarded: 'Declare the struct on `{{owner}}.{{name}}` directly and derive its input from `typeof {{owner}}.{{name}}.Type`',
    },
    check: {
        Program: (_, { sourceCode }) => {
            const recursive = Members.uses(sourceCode, RECURSIVE);
            const paired = Members.uses(sourceCode, STRUCTS)
                .flatMap((use) => {
                    const call = Nodes.call(use);
                    const holder = call === undefined || recursive.some((inner) => Nodes.contains(call, inner)) ? null : whole(sourceCode, call).parent;
                    const key = Nodes.key(holder);
                    const isDeclared = holder?.type === 'VariableDeclarator' && holder.id.type === 'Identifier' && holder.parent.parent?.type !== 'BlockStatement';
                    const owner = holder?.type === 'PropertyDefinition' && holder.static ? holder.parent.parent : null;
                    return [...(isDeclared ? sourceCode.getDeclaredVariables(holder).map((variable) => ({ variable, path: [] })) : []), ...(owner?.type === 'ClassDeclaration' && key !== undefined ? sourceCode.getDeclaredVariables(owner).map((variable) => ({ variable, path: [key] })) : [])];
                })
                .flatMap(({ variable, path }) => Scopes.reads(variable).flatMap((read) => queried(read, [...path, 'Type']).map((node) => ({ node, name: [variable.name, ...path].join('.') }))))
                .map(({ node, name }) => ({ node, messageId: 'paired' as const, data: { name } }));
            const forwarded = Members.uses(sourceCode, OPAQUE).flatMap((use) => {
                const factory = Nodes.call(use);
                const schema = Nodes.call(factory);
                const subject = schema?.arguments[0];
                const model = schema?.parent;
                const isStruct = subject?.type === 'CallExpression' && Members.is(sourceCode, subject.callee, STRUCTS) && !recursive.some((inner) => Nodes.contains(subject, inner));
                const local = model?.type === 'ClassDeclaration' && model.superClass === schema && model.parent.type === 'Program' && model.body.body.length === 0 && model.decorators.length === 0 && (model.implements?.length ?? 0) === 0;
                const binding = isStruct && local && factory?.typeArguments?.params.length === 1 ? sourceCode.getDeclaredVariables(model).find(Scopes.isModuleLevel) : undefined;
                const reads = Scopes.reads(binding);
                const [value, other] = reads.filter(({ parent }) => parent?.type !== 'TSTypeReference');
                const field = value?.parent;
                const owner = field?.type === 'PropertyDefinition' && field.static && field.readonly === true && field.value === value ? field.parent.parent : undefined;
                const base = owner?.type === 'ClassDeclaration' ? owner.superClass : undefined;
                const circular = base !== undefined && base !== null && reads.some((read) => Nodes.contains(base, read));
                return !circular && value !== undefined && other === undefined && owner?.type === 'ClassDeclaration' && owner.id !== null && binding !== undefined && Nodes.key(field) === binding.name
                    ? [{ node: value, messageId: 'forwarded' as const, data: { name: binding.name, owner: owner.id.name } }]
                    : [];
            });
            return [paired, forwarded];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRedundantSchemaType };
