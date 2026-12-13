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

const isStep = (sourceCode: SourceCode, node: ESTree.Node): boolean => node.type === 'CallExpression' && Members.is(sourceCode, Nodes.head(node), STEPS);

const plainStruct = (sourceCode: SourceCode, node: ESTree.Node | null | undefined): boolean => {
    const call = node?.type === 'CallExpression' ? node : undefined;
    const [subject, ...rest] = Pipes.steps(sourceCode, call);
    const piped = subject !== undefined && rest.every((step) => isStep(sourceCode, step)) ? subject : undefined;
    const chained = call === undefined ? undefined : Pipes.method(sourceCode, call, CHAINED)?.subject;
    const applied = call !== undefined && isStep(sourceCode, call) ? call.arguments[0] : undefined;
    const inner = piped ?? chained ?? applied;
    return call !== undefined && (Members.is(sourceCode, call.callee, STRUCTS) ? !Members.uses(sourceCode, RECURSIVE).some((child) => Nodes.contains(call, child)) : plainStruct(sourceCode, inner));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRedundantSchemaType = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a duplicate schema type or a class that only forwards a struct to its owner',
    messages: {
        paired: 'Use `typeof {{name}}.Type` directly and remove the redundant alias',
        forwarded: 'Declare the struct on `{{owner}}.{{name}}` directly and derive its input from `typeof {{owner}}.{{name}}.Type`',
    },
    check: {
        TSTypeAliasDeclaration: (node, { sourceCode }) => {
            const query = node.typeAnnotation.type === 'TSTypeQuery' ? node.typeAnnotation.exprName : undefined;
            const schema = query?.type === 'TSQualifiedName' && query.right.name === 'Type' ? query.left : undefined;
            const owner = schema?.type === 'TSQualifiedName' ? schema.left : schema;
            const declaration = owner?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, owner))?.node : undefined;
            const field = schema?.type === 'TSQualifiedName' && Nodes.isClass(declaration) ? declaration.body.body.find((member) => member.type === 'PropertyDefinition' && member.static && Nodes.key(member) === schema.right.name) : undefined;
            const property = field?.type === 'PropertyDefinition' && field.typeAnnotation === null ? field.value : undefined;
            const initializer = schema?.type === 'Identifier' && declaration?.type === 'VariableDeclarator' ? declaration.init : undefined;
            const value = property ?? initializer;
            const reads = node.parent.type === 'ExportNamedDeclaration' || node.declare || node.typeParameters !== null ? undefined : Scopes.reads(sourceCode.getDeclaredVariables(node)[0]);
            const local = reads !== undefined && !reads.some(({ parent }) => parent?.type === 'ExportSpecifier') && reads.filter((read) => !Nodes.contains(node, read) && read.parent?.type !== 'TSTypeQuery').length < 2;
            return schema !== undefined && local && plainStruct(sourceCode, value) ? [{ node: node.typeAnnotation, messageId: 'paired', data: { name: sourceCode.getText(schema) } }] : [];
        },
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, OPAQUE).flatMap((use) => {
                const factory = Nodes.call(use);
                const schema = Nodes.call(factory);
                const model = schema?.parent;
                const self = factory?.typeArguments?.params[0];
                const isSelf = self?.type === 'TSTypeReference' && Scopes.definition(Scopes.resolve(sourceCode, self.typeName))?.node === model;
                const local = model?.type === 'ClassDeclaration' && model.superClass === schema && model.parent.type === 'Program' && model.body.body.length === 0 && model.decorators.length === 0 && (model.implements?.length ?? 0) === 0;
                const binding = isSelf && local && factory?.typeArguments?.params.length === 1 && plainStruct(sourceCode, schema.arguments[0]) ? sourceCode.getDeclaredVariables(model).find(Scopes.isModuleLevel) : undefined;
                const reads = Scopes.reads(binding);
                const [value, other] = reads.filter(({ parent }) => parent?.type !== 'TSTypeReference');
                const field = value?.parent;
                const owner = field?.type === 'PropertyDefinition' && field.static && field.readonly === true && field.value === value ? field.parent.parent : undefined;
                const base = owner?.type === 'ClassDeclaration' ? owner.superClass : undefined;
                const circular = base !== undefined && base !== null && reads.some((read) => Nodes.contains(base, read));
                return !circular && value !== undefined && other === undefined && owner?.type === 'ClassDeclaration' && owner.id !== null && binding !== undefined && Nodes.key(field) === binding.name ? [{ node: value, messageId: 'forwarded' as const, data: { name: binding.name, owner: owner.id.name } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRedundantSchemaType };
