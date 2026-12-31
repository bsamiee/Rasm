import type { ESTree } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Exports } from '#/ast/exports';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const CATCH_ALLS = { Schema: ['Any', 'Unknown', 'Void'] } satisfies Selector;
const ERRORS = { Data: ['Error', 'TaggedError'], Schema: ['Error', 'TaggedError'] } satisfies Selector;
const UNREACHABLE = { Schema: ['Never'] } satisfies Selector;

const STEPS = ['annotate', 'check', 'encodeKeys'] as const;
const STRUCTS = ['Struct', 'StructWithRest', 'TaggedStruct'] as const;
const DATA = [...STRUCTS, 'Array', 'Literal', 'Literals', 'NonEmptyArray', 'Record', 'TaggedUnion', 'Tuple', 'TupleWithRest', 'Union'] as const;

const PARTS: ReadonlyMap<string, Selector['Schema']> = new Map<string, Selector['Schema']>([
    ['cases', ['TaggedUnion']],
    ['fields', STRUCTS],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternatives = (program: Program, input: Node): readonly ESTree.Node[] => Node.acyclic<readonly ESTree.Node[]>([], (list, again) => program.literal(list, 'ArrayExpression')?.elements.flatMap((node) => (node?.type === 'SpreadElement' ? again(node.argument) : (node ?? []))) ?? [])(input);
const pathSegments = (node: ESTree.Node): readonly { readonly node: ESTree.Node; readonly name: string }[] => (node.type === 'TSQualifiedName' ? [...pathSegments(node.left), { node: node.right, name: node.right.name }] : [node].flatMap((root) => (root.type === 'Identifier' ? [{ node: root, name: root.name }] : [])));

const schemaConstructor = (program: Program, node: Node) =>
    Node.acyclic<ESTree.Node | undefined>(undefined, (schema, again) => {
        const { callee, subject } = program.construction(schema) ?? {};
        const isStep = program.is(callee, { Schema: STEPS }) || (callee?.type === 'MemberExpression' && program.member(callee) === undefined && ['mapFields', ...STEPS].includes(Node.key(callee) ?? ''));
        return program.is(callee, { Schema: DATA }) ? callee : again(isStep ? subject : undefined);
    })(node);

// --- [COMPOSITION] ---------------------------------------------------------------------

const models = defineRules(import.meta.url, {
    'error-class-name': {
        type: 'problem',
        description: 'Require the `Error` suffix on error classes',
        messages: { suffix: { suggest: 'Error class `{{name}}` takes the suffix `Error`' } },
        check: {
            ClassBody: ({ parent }, program) => {
                const node = Node.isClass(parent) ? parent.id : null;
                const base = Node.isClass(parent) ? Node.head(program.origin(Node.head(parent.superClass))) : undefined;
                return (
                    node !== null &&
                    !node.name.endsWith('Error') &&
                    program.is(base?.type === 'TSInstantiationExpression' ? base.expression : base, ERRORS) && {
                        node,
                        messageId: 'suffix',
                        data: { name: node.name },
                        to: Exports.of(program).has(parent) ? undefined : [{ range: [node.range[1], node.range[1]], text: 'Error' }, ...program.source.getDeclaredVariables(parent).flatMap((variable) => Edits.rename(program, variable, `${node.name}Error`))],
                    }
                );
            },
        },
    },
    'no-catch-all-before-union-member': {
        type: 'problem',
        description: 'Report a schema accepting every value listed before other union members',
        messages: { shadowed: { suggest: 'Place `{{name}}` after the specific schemas it prevents from decoding' } },
        uses: { Schema: ['Union'] },
        member: (member, program) => {
            const [members, options] = Node.call(member)?.arguments ?? [];
            const schemas = program.isOption(options, 'mode', [undefined, 'anyOf']) ? alternatives(program, members) : [];
            const last = schemas.findLastIndex((node) => !program.is(program.origin(node), UNREACHABLE));
            const reorder = (position: number) => schemas.slice(position, last + 1).map((schema, index, run) => ({ range: schema.range, text: program.source.getText(run[index + 1] ?? run[0] ?? schema) }));
            return schemas.slice(0, Math.max(last, 0)).map((node, position) => program.is(program.origin(node), CATCH_ALLS) && { node, messageId: 'shadowed', data: { name: program.source.getText(node) }, to: reorder(position) });
        },
    },
    'no-hidden-schema-class': {
        type: 'problem',
        description: 'Report a private schema class an exported class holds as a static',
        messages: { hidden: 'Consumers cannot name private class `{{name}}` through static `{{key}}`. Export `{{name}}`, or declare a schema value when it has no members or brand' },
        uses: { Schema: ['Class', 'Error', 'Opaque', 'TaggedClass', 'TaggedError'] },
        member: (member, program) => {
            const model = Node.owner(Node.call(Node.call(member)), 'ClassDeclaration', 'superClass');
            const holders = model === undefined || Exports.of(program).has(model) ? [] : Exports.of(program).members;
            return holders.map(({ key = '', node, value }) => node.type === 'PropertyDefinition' && node.static && program.definition(value)?.node === model && { node: value, messageId: 'hidden', data: { key, name: program.source.getText(value) } });
        },
    },
    'no-redundant-schema-type': {
        type: 'problem',
        description: 'Report a private alias for the decoded type of a schema',
        messages: { paired: { fix: 'Use `typeof {{name}}` directly and remove the redundant alias' } },
        check: {
            TSTypeAliasDeclaration: (node, program) => {
                const { typeAnnotation, typeParameters, declare, parent, id } = node;
                const objectType = typeAnnotation.type === 'TSIndexedAccessType' && Node.isLiteral(Node.as(typeAnnotation.indexType, 'TSLiteralType')?.literal, 'Type') ? typeAnnotation.objectType : undefined;
                const query = Node.as(objectType?.type === 'TSParenthesizedType' ? objectType.typeAnnotation : (objectType ?? typeAnnotation), 'TSTypeQuery')?.exprName;
                const path = query === undefined ? [] : pathSegments(query);
                const isDecoded = objectType !== undefined || path.at(-1)?.name === 'Type';
                const [root, ...fields] = objectType === undefined ? path.slice(0, -1) : path;
                const binding = program.variable(root?.node);
                const declaration = program.definition(binding)?.node;
                const member = Node.isClass(declaration) ? declaration.body.body.find((entry) => entry.type === 'PropertyDefinition' && entry.static && entry.readonly && Node.key(entry) === fields[0]?.name) : undefined;
                const from = Node.as(declaration, 'VariableDeclarator')?.init ?? Node.as(member, 'PropertyDefinition')?.value;
                const schema = isDecoded ? schemaConstructor(program, from) : undefined;
                const [projection, , ...deeper] = member === undefined ? fields : fields.slice(1);
                const isNamed = projection === undefined || (fields.length - Number(member !== undefined) === 2 && deeper.length === 0 && program.is(schema, { Schema: PARTS.get(projection.name) ?? [] }));

                const isPrivate = parent.type !== 'ExportNamedDeclaration' && !declare && typeParameters === null && !Exports.of(program).has(node);
                const reads = program.reads(id);
                const [site, ...sites] = reads.filter((read) => !Node.contains(node, read) && Node.is('TSTypeReference', 'TSInterfaceHeritage', 'TSClassImplements')(read.parent));
                const isReplaceable = site?.parent?.type === 'TSTypeReference' && sites.length === 0 && root !== undefined && program.lookup(site, root.name) === binding;
                const isLocal = isPrivate && !reads.some((read) => read.parent?.type === 'ExportSpecifier') && (site === undefined ? root?.name === id.name : isReplaceable);
                const name = query === undefined ? '' : `${program.source.getText(query)}${objectType === undefined ? '' : '.Type'}`;
                const canReplace = site !== undefined && program.source.getCommentsBefore(node).length === 0;
                return isLocal && isNamed && schema !== undefined && { node: typeAnnotation, messageId: 'paired', data: { name }, to: canReplace ? [Edits.remove(program, node), { range: (site.parent ?? site).range, text: `typeof ${name}` }] : undefined };
            },
        },
    },
    'prefer-schema-tag': {
        type: 'suggestion',
        description: 'Derive a literal constructor default from its schema',
        messages: { tag: { fix: '`Schema.tag` supplies the literal and its constructor default together. Keep any decoding default on the resulting schema' } },
        templates: ['$schema', 'Schema.withDecodingDefaultKey($schema, $default)', 'Schema.withDecodingDefaultKey($schema, $default, $options)'].map((form) => ({
            messageId: 'tag',
            from: `Schema.withConstructorDefault(${form.replace('$schema', 'Schema.Literal($tag)')}, Effect.succeed($tag))`,
            to: form.replace('$schema', 'Schema.tag($tag)'),
        })),
        rewrite: ({ $tag }, program, _node, { to }) => (program.value($tag)?.value ?? undefined) !== undefined && to,
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { models };
