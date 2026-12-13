import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STEPS = ['annotate', 'brand', 'check', 'encodeKeys', 'mapFields'];
const SUSPENDED = /\bsuspend\b/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const types = (name: ESTree.Node | undefined): readonly ESTree.Node[] => {
    const query = name?.parent;
    const isTypeOnly = query?.type === 'TSQualifiedName' && query.right.name === 'Type' && query.parent.type === 'TSTypeQuery' && !(query.parent.parent.type === 'TSUnionType' && query.parent.parent.parent.type === 'TSTypeAliasDeclaration');
    return isTypeOnly ? [query] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferSchemaOpaque = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a schema whose type is spelled apart from it', recommended: 'recommended' },
        messages: {
            paired: '`{{name}}` names a schema while its type is spelled apart, declare one class with `Schema.Opaque` that is both',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const isStep = (node: ESTree.Node) => node.type === 'CallExpression' && Members.is(sourceCode, node.callee, { Schema: STEPS });
        const whole = (node: ESTree.Node): ESTree.Node => {
            const { parent } = node;
            const held = parent?.type === 'MemberExpression' && parent.object === node ? parent.parent : parent;
            const call = held?.type === 'CallExpression' ? held : undefined;
            const [first, ...rest] = call?.arguments ?? [];
            const key = Nodes.key(call?.callee) ?? '';
            const isPiped = first === node && Members.is(sourceCode, call?.callee, { Function: ['pipe'] }) && rest.every(isStep);
            const isChained = call !== undefined && first !== node && (STEPS.includes(key) || (key === 'pipe' && call.arguments.every(isStep)));
            const isApplied = call !== undefined && first === node && isStep(call);
            return call !== undefined && (isPiped || isChained || isApplied) ? whole(call) : node;
        };
        return {
            Program: () => {
                const holders = Members.uses(sourceCode, { Schema: ['Struct', 'StructWithRest', 'TaggedStruct'] })
                    .flatMap(({ parent }) => (parent?.type === 'CallExpression' && !SUSPENDED.test(sourceCode.getText(parent)) ? [whole(parent).parent] : []))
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
                              .flatMap((read) => (Nodes.key(read.parent) === key ? types(read.parent ?? undefined) : []))
                              .map((node) => ({ node, name: `${owner.id?.name}.${key}` }))
                        : [];
                });
                [...declared, ...statics].forEach(({ node, name }) => context.report({ node, messageId: 'paired', data: { name } }));
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferSchemaOpaque };
