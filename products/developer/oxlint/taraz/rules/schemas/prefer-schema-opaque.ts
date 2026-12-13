import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STEPS = { Schema: ['annotate', 'brand', 'check', 'encodeKeys', 'mapFields'] };
const CHAINED = new Set(STEPS.Schema);
const STRUCTS = { Schema: ['Struct', 'StructWithRest', 'TaggedStruct'] };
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
    const isTyped = key === undefined && parent?.type === 'TSTypeQuery' && !(parent.parent.type === 'TSUnionType' && parent.parent.parent.type === 'TSTypeAliasDeclaration');
    return [...(isTyped ? [node] : []), ...(isQualified ? queried(parent, rest) : [])];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferSchemaOpaque = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a schema whose type is spelled apart from it',
    messages: { paired: '`{{name}}` names a schema while its type is spelled apart, declare one class with `Schema.Opaque` that is both' },
    check: {
        Program: (_, { sourceCode }) => {
            const recursive = Members.uses(sourceCode, RECURSIVE);
            return Members.uses(sourceCode, STRUCTS)
                .flatMap((use) => {
                    const call = Nodes.call(use);
                    const holder = call === undefined || recursive.some((inner) => Nodes.contains(call, inner)) ? null : whole(sourceCode, call).parent;
                    const key = Nodes.key(holder);
                    const isDeclared = holder?.type === 'VariableDeclarator' && holder.id.type === 'Identifier' && holder.parent.parent?.type !== 'BlockStatement';
                    const owner = holder?.type === 'PropertyDefinition' && holder.static ? holder.parent.parent : null;
                    return [...(isDeclared ? sourceCode.getDeclaredVariables(holder).map((variable) => ({ variable, path: [] })) : []), ...(owner?.type === 'ClassDeclaration' && key !== undefined ? sourceCode.getDeclaredVariables(owner).map((variable) => ({ variable, path: [key] })) : [])];
                })
                .flatMap(({ variable, path }) => Scopes.reads(variable).flatMap((read) => queried(read, [...path, 'Type']).map((node) => ({ node, name: [variable.name, ...path].join('.') }))))
                .map(({ node, name }) => ({ node, messageId: 'paired', data: { name } }));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferSchemaOpaque };
