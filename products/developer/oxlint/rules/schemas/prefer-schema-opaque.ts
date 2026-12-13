import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STEPS = { Schema: ['annotate', 'brand', 'check', 'encodeKeys', 'mapFields'] };
const STRUCTS = { Schema: ['Struct', 'StructWithRest', 'TaggedStruct'] };
const RECURSIVE = { Schema: ['suspend'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const types = (name: ESTree.Node | null | undefined): readonly ESTree.Node[] => {
    const query = name?.parent;
    const isTypeOnly = query?.type === 'TSQualifiedName' && query.right.name === 'Type' && query.parent.type === 'TSTypeQuery' && !(query.parent.parent.type === 'TSUnionType' && query.parent.parent.parent.type === 'TSTypeAliasDeclaration');
    return isTypeOnly ? [query] : [];
};

const isStep = (sourceCode: SourceCode, node: ESTree.Node): boolean => node.type === 'CallExpression' && Members.is(sourceCode, node.callee, STEPS);

const whole = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node => {
    const { parent } = node;
    const held = parent?.type === 'MemberExpression' && parent.object === node ? parent.parent : parent;
    const call = held?.type === 'CallExpression' ? held : undefined;
    const [subject, ...rest] = Pipes.steps(sourceCode, call);
    const isPiped = subject === node && rest.every((argument) => isStep(sourceCode, argument));
    const isChained = call !== undefined && call.arguments[0] !== node && STEPS.Schema.includes(Nodes.key(call.callee) ?? '');
    const isApplied = call !== undefined && call.arguments[0] === node && isStep(sourceCode, call);
    return call !== undefined && (isPiped || isChained || isApplied) ? whole(sourceCode, call) : node;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferSchemaOpaque = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a schema whose type is spelled apart from it',
    messages: { paired: '`{{name}}` names a schema while its type is spelled apart, declare one class with `Schema.Opaque` that is both' },
    check: {
        Program: (_, { sourceCode }) => {
            const recursive = Members.uses(sourceCode, RECURSIVE);
            const holders = Members.uses(sourceCode, STRUCTS)
                .flatMap(({ parent }) => (parent?.type === 'CallExpression' && !recursive.some((use) => Nodes.contains(parent, use)) ? [whole(sourceCode, parent).parent] : []))
                .filter((holder) => holder !== null);
            const declared = holders
                .flatMap((holder) => (holder.type === 'VariableDeclarator' && holder.id.type === 'Identifier' && holder.parent.parent?.type !== 'BlockStatement' ? sourceCode.getDeclaredVariables(holder) : []))
                .flatMap((variable) => Scopes.reads(variable).flatMap(types).map((node) => ({ node, name: variable.name })));
            const statics = holders.flatMap((holder) => {
                const owner = holder.type === 'PropertyDefinition' && holder.static ? holder.parent.parent : undefined;
                const key = Nodes.key(holder);
                return owner?.type === 'ClassDeclaration' && key !== undefined
                    ? sourceCode
                          .getDeclaredVariables(owner)
                          .flatMap(Scopes.reads)
                          .flatMap((read) => (Nodes.key(read.parent) === key ? types(read.parent) : []))
                          .map((node) => ({ node, name: `${owner.id?.name}.${key}` }))
                    : [];
            });
            return [...declared, ...statics].map(({ node, name }) => ({ node, messageId: 'paired', data: { name } }));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferSchemaOpaque };
