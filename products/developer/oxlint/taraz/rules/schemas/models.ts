import type { ESTree, Fixer } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Exports } from '#/ast/exports';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import type { Captures } from '#/ast/templates';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const ERRORS = { Cause: ['YieldableError'], Data: ['Error', 'TaggedError'], Schema: ['Error', 'TaggedError'] };
const CATCH_ALLS = { Schema: ['Any', 'Unknown', 'Void'] };
const UNREACHABLE = { Schema: ['Never'] };
const STEPS = ['annotate', 'check', 'encodeKeys', 'mapFields'];
const CHAINED = new Set(STEPS);
const STRUCTS = ['Struct', 'StructWithRest', 'TaggedStruct'];
const DATA = [...STRUCTS, 'Array', 'Literal', 'Literals', 'NonEmptyArray', 'Record', 'TaggedUnion', 'Tuple', 'TupleWithRest', 'Union'];
const PARTS = new Map([
    ['fields', STRUCTS],
    ['cases', ['TaggedUnion']],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternatives = (program: Program, input: Site, seen: ReadonlySet<ESTree.Node> = new Set()): readonly ESTree.Node[] => {
    const listed = Nodes.as(program.origin(input, 'unescaped'), 'ArrayExpression');
    return listed === undefined || seen.has(listed) ? [] : listed.elements.flatMap((node) => (node?.type === 'SpreadElement' ? alternatives(program, node.argument, new Set([...seen, listed])) : (node ?? [])));
};

const schemaCall = (program: Program, node: Site): ESTree.CallExpression | undefined => {
    const call = Nodes.as(node === null || node === undefined ? undefined : Nodes.unwrap(node), 'CallExpression');
    const isStep = (step: ESTree.Node): boolean => step.type === 'CallExpression' && program.is(Nodes.head(step), { Schema: STEPS });
    const [subject, ...steps] = program.steps(call);
    const chained = call === undefined ? undefined : program.method(call, CHAINED)?.subject;
    const applied = call !== undefined && isStep(call) ? call.arguments[0] : undefined;
    const inner = (steps.every(isStep) ? subject : undefined) ?? chained ?? applied;
    return call === undefined || program.is(call.callee, { Schema: DATA }) ? call : schemaCall(program, inner);
};

const names = (node: ESTree.Node): readonly { readonly node: ESTree.Node; readonly name: string }[] => (node.type === 'TSQualifiedName' ? [...names(node.left), { node: node.right, name: node.right.name }] : [node].flatMap((held) => (held.type === 'Identifier' ? [{ node: held, name: held.name }] : [])));

// --- [COMPOSITION] ---------------------------------------------------------------------

const models = defineRules(import.meta.url, {
    'error-class-name': {
        type: 'problem',
        description: 'Require the `Error` suffix on error classes',
        messages: { suffix: { suggest: 'Error class `{{name}}` takes the suffix `Error`' } },
        check: {
            ClassBody: ({ parent }, program) => {
                const node = Nodes.isClass(parent) ? parent.id : null;
                const base = Nodes.isClass(parent) ? Nodes.head(program.origin(Nodes.head(parent.superClass))) : undefined;
                return (
                    node !== null &&
                    !node.name.endsWith('Error') &&
                    program.is(base?.type === 'TSInstantiationExpression' ? base.expression : base, ERRORS) && {
                        node,
                        messageId: 'suffix',
                        data: { name: node.name },
                        to: Exports.of(program).has(parent) ? undefined : (fixer: Fixer) => [fixer.insertTextAfter(node, 'Error'), ...program.source.getDeclaredVariables(parent).flatMap((variable) => Edits.rename(program, variable, `${node.name}Error`))],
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
            const [members, options] = Nodes.call(member)?.arguments ?? [];
            const mode = program.property(options, 'mode');
            const known = program.value(mode);
            const isFirstMatch = mode === null || (known !== undefined && (known.value === undefined || known.value === 'anyOf'));
            const listed = isFirstMatch ? alternatives(program, members) : [];
            const last = listed.findLastIndex((node) => !program.is(program.origin(node), UNREACHABLE));
            const moved = (position: number) => (fixer: Fixer) => listed.slice(position, last + 1).map((held, index, run) => fixer.replaceText(held, program.text(run[index + 1] ?? run[0] ?? held)));
            return listed.slice(0, Math.max(last, 0)).map((node, position) => program.is(program.origin(node), CATCH_ALLS) && { node, messageId: 'shadowed', data: { name: program.text(node) }, to: moved(position) });
        },
    },
    'no-hidden-schema-class': {
        type: 'problem',
        description: 'Report a private schema class an exported class holds as a static',
        messages: { hidden: 'Consumers cannot name private class `{{name}}` through static `{{key}}`. Export `{{name}}`, or declare a schema value when it has no members or brand' },
        uses: { Schema: ['Class', 'Error', 'Opaque', 'TaggedClass', 'TaggedError'] },
        member: (member, program) => {
            const model = Nodes.owner(Nodes.call(Nodes.call(member)), 'ClassDeclaration', 'superClass');
            const holders = model === undefined || Exports.of(program).has(model) ? [] : Exports.of(program).members;
            return holders.map(({ key = '', node, value }) => node.type === 'PropertyDefinition' && node.static && program.definition(value)?.node === model && { node: value, messageId: 'hidden', data: { key, name: program.text(value) } });
        },
    },
    'no-redundant-schema-type': {
        type: 'problem',
        description: 'Report a private alias for the decoded type of a schema',
        messages: { paired: { fix: 'Use `typeof {{name}}` directly and remove the redundant alias' } },
        check: {
            TSTypeAliasDeclaration: (node, program) => {
                const { typeAnnotation, typeParameters, declare, parent, id } = node;
                const indexed = typeAnnotation.type === 'TSIndexedAccessType' && Nodes.isLiteral(Nodes.as(typeAnnotation.indexType, 'TSLiteralType')?.literal, 'Type') ? typeAnnotation.objectType : undefined;
                const query = Nodes.as(indexed?.type === 'TSParenthesizedType' ? indexed.typeAnnotation : (indexed ?? typeAnnotation), 'TSTypeQuery')?.exprName;
                const path = query === undefined ? [] : names(query);
                const isDecoded = indexed !== undefined || path.at(-1)?.name === 'Type';
                const [root, ...fields] = indexed === undefined ? path.slice(0, -1) : path;
                const binding = program.variable(root?.node);
                const declaration = program.definition(binding)?.node;
                const member = Nodes.isClass(declaration) ? declaration.body.body.find((entry) => entry.type === 'PropertyDefinition' && entry.static && entry.readonly && Nodes.key(entry) === fields[0]?.name) : undefined;
                const from = Nodes.as(declaration, 'VariableDeclarator')?.init ?? Nodes.as(member, 'PropertyDefinition')?.value;
                const schema = isDecoded ? schemaCall(program, from) : undefined;
                const [projection, , ...deeper] = member === undefined ? fields : fields.slice(1);
                const isNamed = projection === undefined || (fields.length - Number(member !== undefined) === 2 && deeper.length === 0 && program.is(schema?.callee, { Schema: PARTS.get(projection.name) ?? [] }));

                const isPrivate = parent.type !== 'ExportNamedDeclaration' && !declare && typeParameters === null && !Exports.of(program).has(node);
                const reads = program.reads(id);
                const [site, ...sites] = reads.filter((read) => !Nodes.contains(node, read) && Nodes.is('TSTypeReference', 'TSInterfaceHeritage', 'TSClassImplements')(read.parent));
                const isReplaceable = site?.parent?.type === 'TSTypeReference' && sites.length === 0 && root !== undefined && program.lookup(site, root.name) === binding;
                const isLocal = isPrivate && !reads.some((read) => read.parent?.type === 'ExportSpecifier') && (site === undefined ? root?.name === id.name : isReplaceable);
                const name = query === undefined ? '' : `${program.text(query)}${indexed === undefined ? '' : '.Type'}`;
                const canReplace = site !== undefined && program.source.getCommentsBefore(node).length === 0;
                return isLocal && isNamed && schema !== undefined && { node: typeAnnotation, messageId: 'paired', data: { name }, to: canReplace ? (fixer: Fixer) => [Edits.remove(program, node), fixer.replaceText(site.parent ?? site, `typeof ${name}`)] : undefined };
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
            when: ({ $tag }: Captures, program: Program) => (program.value($tag)?.value ?? undefined) !== undefined,
        })),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { models };
