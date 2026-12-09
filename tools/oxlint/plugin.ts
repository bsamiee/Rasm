import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import { type Definition, definePlugin, defineRule, type ESTree, type Scope, type SourceCode, type Variable } from '@oxlint/plugins';
import { Array, Function, Match, Number, Option, Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameOf = (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name);
const bindable = (name: string) => isIdentifierName(name) && !isKeyword(name) && !isStrictBindReservedWord(name, true);
const isExported = ({ references }: Variable) => references.some(({ identifier }) => ['ExportDefaultDeclaration', 'ExportSpecifier', 'TSExportAssignment'].includes(identifier.parent.type));
const keyOf = Match.type<ESTree.ObjectProperty['key']>().pipe(
    Match.when({ type: 'Identifier' }, ({ name }) => name),
    Match.when({ type: 'Literal', value: Predicate.or(Predicate.isString, Predicate.isNumber) }, ({ value }) => `${value}`),
    Match.option,
);
const keysOf = (holder: ESTree.Node): readonly string[] =>
    Match.value(holder).pipe(
        Match.when({ type: Match.is('TSAsExpression', 'TSSatisfiesExpression') }, ({ expression }) => keysOf(expression)),
        Match.when({ type: 'ObjectExpression' }, ({ properties }) => properties.flatMap((property) => (property.type === 'Property' && !property.computed ? Option.toArray(keyOf(property.key)) : []))),
        Match.when({ type: Match.is('ClassDeclaration', 'ClassExpression') }, ({ body }) => body.body.flatMap((element) => (element.type === 'PropertyDefinition' && element.static && !element.computed ? Option.toArray(keyOf(element.key)) : []))),
        Match.orElse(() => []),
    );
const outer = (node: ESTree.Node): ESTree.Node | null =>
    Match.value(node.parent).pipe(
        Match.when({ type: Match.is('ParenthesizedExpression', 'TSAsExpression', 'TSSatisfiesExpression', 'TSInstantiationExpression', 'TSNonNullExpression', 'TSTypeAssertion') }, outer),
        Match.orElse((parent) => parent),
    );
const branches = (sourceCode: SourceCode, node: ESTree.Node): boolean =>
    Match.value(node).pipe(
        Match.when({ type: Match.is('ConditionalExpression', 'LogicalExpression', 'IfStatement', 'SwitchStatement', 'ForStatement', 'ForInStatement', 'ForOfStatement', 'WhileStatement', 'DoWhileStatement') }, Function.constTrue),
        Match.when({ type: Match.is('FunctionExpression', 'ArrowFunctionExpression', 'FunctionDeclaration') }, Function.constFalse),
        Match.orElse((held) =>
            (sourceCode.visitorKeys[held.type] ?? [])
                .flatMap((key) => (Predicate.hasProperty(held, key) ? Array.ensure(held[key]) : []))
                .filter((child): child is ESTree.Node => Predicate.hasProperty(child, 'type') && Predicate.isString(child.type))
                .some((child) => branches(sourceCode, child)),
        ),
    );
const suite = (callee: ESTree.Node): boolean =>
    Match.value(callee).pipe(
        Match.when({ type: 'Identifier', name: Match.is('describe', 'suite') }, Function.constTrue),
        Match.when({ type: 'MemberExpression' }, ({ object }) => suite(object)),
        Match.when({ type: 'CallExpression' }, (call) => suite(call.callee)),
        Match.orElse(Function.constFalse),
    );
const literal = (node: ESTree.Node | null): boolean =>
    Match.value(node).pipe(
        Match.when({ type: 'Literal' }, ({ value }) => Predicate.isString(value) || Predicate.isNumber(value) || Predicate.isBoolean(value) || Predicate.isBigInt(value)),
        Match.when({ type: 'TemplateLiteral' }, ({ expressions }) => Array.isReadonlyArrayEmpty(expressions)),
        Match.when({ type: 'UnaryExpression', operator: '-', argument: { type: 'Literal', value: Predicate.isNumber } }, Function.constTrue),
        Match.when({ type: 'TSAsExpression', typeAnnotation: { type: 'TSTypeReference', typeName: { type: 'Identifier', name: 'const' } } }, ({ expression }) => literal(expression)),
        Match.orElse(Function.constFalse),
    );
const holderDepth = (sourceCode: SourceCode, node: ESTree.Node): Option.Option<number> =>
    Match.value(node.parent).pipe(
        Match.when({ type: 'Property', value: (value: unknown) => value === node }, (property) => Option.map(holderDepth(sourceCode, property.parent), Number.increment)),
        Match.when({ type: 'PropertyDefinition', static: true, value: (value: unknown) => value === node, parent: { type: 'ClassBody' } }, (definition) => Option.map(holderDepth(sourceCode, definition.parent.parent), Number.increment)),
        Match.when({ type: Match.is('TSAsExpression', 'TSSatisfiesExpression', 'VariableDeclaration') }, (parent) => holderDepth(sourceCode, parent)),
        Match.when({ type: 'VariableDeclarator', init: (init: unknown) => init === node }, (declarator) => holderDepth(sourceCode, declarator.parent)),
        Match.when({ type: 'CallExpression', callee: { type: 'MemberExpression', computed: false, object: { type: 'Identifier', name: 'Object' }, property: { name: 'assign' } }, arguments: (values: readonly unknown[]) => values.includes(node) }, (call) =>
            Option.filter(holderDepth(sourceCode, call), () => sourceCode.isGlobalReference(call.callee.object)),
        ),
        Match.when({ type: Match.is('ExportDefaultDeclaration', 'ExportNamedDeclaration') }, () => Option.some(0)),
        Match.when({ type: 'Program' }, () => Option.liftPredicate(0, () => sourceCode.getDeclaredVariables(node).some(isExported))),
        Match.orElse(() => Option.none()),
    );
const resolve = (sourceCode: SourceCode, node: ESTree.Node) => Option.fromNullishOr(sourceCode.getScope(node).references.find(({ identifier }) => identifier === node)?.resolved);
const imported = (sourceCode: SourceCode, node: ESTree.Node): Option.Option<{ readonly source: string; readonly name: string }> =>
    resolve(sourceCode, node).pipe(
        Option.flatMapNullishOr(({ defs }) => defs[0]),
        Option.flatMap(
            Match.type<Definition>().pipe(
                Match.when({ type: 'ImportBinding', node: { type: 'ImportSpecifier' }, parent: { type: 'ImportDeclaration' } }, (definition) => ({ source: definition.parent.source.value, name: nameOf(definition.node.imported) })),
                Match.when({ type: 'ImportBinding', node: { type: 'ImportNamespaceSpecifier' }, parent: { type: 'ImportDeclaration' } }, (definition) => ({ source: definition.parent.source.value, name: '*' })),
                Match.option,
            ),
        ),
    );
const fromEffect = (sourceCode: SourceCode, node: ESTree.Node, spec: { readonly module: string; readonly members?: readonly string[] }): boolean =>
    Option.exists(imported(sourceCode, node), ({ source, name }) => source === `effect/${spec.module}` && (spec.members?.includes(name) ?? true)) ||
    (node.type === 'MemberExpression' && !node.computed && (spec.members?.includes(node.property.name) ?? true) && Option.exists(imported(sourceCode, node.object), ({ source, name }) => (source === 'effect' && name === spec.module) || (source === `effect/${spec.module}` && name === '*')));
const propertyOf = (node: ESTree.Node | undefined, key: string): Option.Option<ESTree.ObjectProperty> =>
    node?.type === 'ObjectExpression' ? Array.findFirst(node.properties, (property): property is ESTree.ObjectProperty => property.type === 'Property' && property.kind === 'init' && !property.computed && Option.contains(keyOf(property.key), key)) : Option.none();
const unwrapHeritage = (node: ESTree.Node | null): Option.Option<ESTree.Node> =>
    Match.value(node).pipe(
        Match.when(Predicate.isNull, () => Option.none<ESTree.Node>()),
        Match.when({ type: 'CallExpression' }, ({ callee }) => unwrapHeritage(callee)),
        Match.when({ type: Match.is('TSInstantiationExpression', 'ParenthesizedExpression') }, ({ expression }) => unwrapHeritage(expression)),
        Match.orElse((held): Option.Option<ESTree.Node> => Option.some(held)),
    );
const isNumeric = (node: ESTree.Node): boolean => (node.type === 'Literal' && Predicate.isNumber(node.value)) || (node.type === 'UnaryExpression' && node.operator === '-' && node.argument.type === 'Literal' && Predicate.isNumber(node.argument.value));

// --- [COMPOSITION] ---------------------------------------------------------------------

export default definePlugin({
    meta: { name: 'rasm' },
    rules: {
        'error-naming': defineRule({
            meta: {
                messages: {
                    errorClass: 'Rename error class `{{name}}` to end with `Error`',
                    errorFilename: 'Rename error module `{{filename}}` to `errors.ts`',
                    errorExport: 'Rename exported symbol `{{name}}` in `errors.ts` to end with `Error`',
                },
            },
            createOnce: (context) => ({
                Program: (node) => {
                    Option.liftPredicate(node, () => /(?:^|[\\/])(?:error|failure|failures)\.ts$/u.test(context.filename)).pipe(Option.match({ onNone: Function.constVoid, onSome: () => context.report({ node, messageId: 'errorFilename', data: { filename: context.filename } }) }));
                    Option.liftPredicate(node.body, () => /(?:^|[\\/])errors\.ts$/u.test(context.filename))
                        .pipe(Option.getOrElse(Array.empty))
                        .flatMap(
                            Match.type<ESTree.Program['body'][number]>().pipe(
                                Match.when({ type: 'ExportDefaultDeclaration' }, (statement): readonly { readonly name: string; readonly node: ESTree.Node }[] => [{ name: 'default', node: statement }]),
                                Match.when({ type: 'ExportNamedDeclaration' }, (statement): readonly { readonly name: string; readonly node: ESTree.Node }[] => [
                                    ...statement.specifiers.map((specifier) => ({ name: nameOf(specifier.exported), node: specifier })),
                                    ...Option.toArray(Option.fromNullishOr(statement.declaration)).flatMap((declaration) =>
                                        context.sourceCode
                                            .getDeclaredVariables(declaration)
                                            .filter(({ scope }) => scope === context.sourceCode.getScope(statement))
                                            .flatMap(({ identifiers }) => identifiers)
                                            .map((identifier) => ({ name: identifier.name, node: identifier })),
                                    ),
                                ]),
                                Match.orElse(() => []),
                            ),
                        )
                        .filter(({ name }) => !name.endsWith('Error'))
                        .forEach(({ name, node: reported }) => context.report({ node: reported, messageId: 'errorExport', data: { name } }));
                },
                ':matches(ClassDeclaration, ClassExpression)': (node: ESTree.Class) =>
                    Option.fromNullishOr(node.id).pipe(
                        Option.filter(({ name }) => !name.endsWith('Error')),
                        Option.filter(() =>
                            Option.exists(
                                unwrapHeritage(node.superClass),
                                (base) =>
                                    (base.type === 'Identifier' && base.name === 'Error' && context.sourceCode.isGlobalReference(base)) ||
                                    (base.type === 'MemberExpression' && !base.computed && base.property.name === 'Error' && base.object.type === 'Identifier' && base.object.name === 'globalThis' && context.sourceCode.isGlobalReference(base.object)) ||
                                    fromEffect(context.sourceCode, base, { module: 'Schema', members: ['Error', 'TaggedError'] }) ||
                                    fromEffect(context.sourceCode, base, { module: 'Data', members: ['Error', 'TaggedError'] }) ||
                                    fromEffect(context.sourceCode, base, { module: 'Cause', members: ['YieldableError'] }),
                            ),
                        ),
                        Option.match({ onNone: Function.constVoid, onSome: (id) => context.report({ node: id, messageId: 'errorClass', data: { name: id.name } }) }),
                    ),
            }),
        }),
        'max-params': defineRule({
            meta: { messages: { maxParams: 'Take one record keyed by role in place of {{count}} positional parameters, repository-owned signatures take at most 3' } },
            createOnce: (context) => ({
                ':matches(FunctionDeclaration, FunctionExpression, ArrowFunctionExpression, TSDeclareFunction, TSEmptyBodyFunctionExpression, TSFunctionType, TSMethodSignature, TSCallSignatureDeclaration)': (node: Extract<ESTree.Node, { readonly params: readonly ESTree.ParamPattern[] }>) => {
                    const holder = Match.value(node.parent).pipe(
                        Match.when({ type: 'Property', parent: { type: 'ObjectExpression' } }, ({ parent }) => parent),
                        Match.orElse(() => node),
                    );
                    const fixed = Match.value({ member: node.parent, call: holder.parent }).pipe(
                        Match.when({ member: { kind: 'constructor' } }, Function.constFalse),
                        Match.when({ member: { override: true } }, Function.constTrue),
                        Match.when({ member: { type: 'TSTypeParameterInstantiation', parent: { type: Match.is('CallExpression', 'NewExpression') } } }, Function.constTrue),
                        Match.when({ member: { type: Match.is('MethodDefinition', 'PropertyDefinition'), static: false, accessibility: Predicate.isNullish, key: { type: 'Identifier' }, parent: { parent: { implements: (list: readonly unknown[] = []) => list.length > 0 } } } }, Function.constTrue),
                        Match.when({ call: { type: Match.is('CallExpression', 'NewExpression'), arguments: (values: readonly unknown[]) => values.includes(holder) } }, () =>
                            node.params.some((param) => param.type !== 'AssignmentPattern' && param.type !== 'TSParameterProperty' && Predicate.isNullish(param.typeAnnotation)),
                        ),
                        Match.orElse(Function.constFalse),
                    );
                    const count = node.params.flatMap((param) =>
                        Match.value(param).pipe(
                            Match.when({ type: 'RestElement', argument: { type: 'ArrayPattern' } }, ({ argument }) => argument.elements),
                            Match.when({ type: 'Identifier', name: 'this' }, Array.empty),
                            Match.orElse(Array.of),
                        ),
                    ).length;
                    Option.liftPredicate(count, (held) => held > 3 && !fixed).pipe(Option.match({ onNone: Function.constVoid, onSome: (held) => context.report({ node, messageId: 'maxParams', data: { count: held } }) }));
                },
            }),
        }),
        'max-nested-callbacks': defineRule({
            meta: { messages: { nestedCallbacks: 'Flatten {{depth}} nested callbacks into one pipe or generator, at most 3' } },
            createOnce: (context) => ({
                ':matches(FunctionExpression, ArrowFunctionExpression)': (node: ESTree.Function | ESTree.ArrowFunctionExpression) =>
                    Option.liftPredicate(
                        Array.unfold(
                            Option.some(context.sourceCode.getScope(node)),
                            Option.map((scope): readonly [Scope, Option.Option<Scope>] => [scope, Option.fromNullishOr(scope.upper)]),
                        ).filter(
                            ({ type, block }) =>
                                type === 'function' &&
                                Match.value({ block, call: outer(block) }).pipe(
                                    Match.when({ call: { type: 'CallExpression', callee: suite } }, Function.constFalse),
                                    Match.when({ block: { type: 'ArrowFunctionExpression', expression: true }, call: { type: 'CallExpression' } }, ({ block: { body } }) => branches(context.sourceCode, body)),
                                    Match.when({ block: { type: Match.is('FunctionExpression', 'ArrowFunctionExpression'), generator: false }, call: { type: 'CallExpression' } }, Function.constTrue),
                                    Match.when({ block: { type: 'FunctionExpression', generator: true }, call: { type: 'CallExpression' } }, ({ call }) => outer(call)?.type === 'CallExpression'),
                                    Match.orElse(Function.constFalse),
                                ),
                        ),
                        (callbacks) => callbacks.length > 3 && callbacks[0]?.block === node,
                    ).pipe(Option.match({ onNone: Function.constVoid, onSome: ({ length }) => context.report({ node, messageId: 'nestedCallbacks', data: { depth: length - 1 } }) })),
            }),
        }),
        'no-aliased-binding': defineRule({
            meta: {
                messages: {
                    aliasedImport: 'Import `{{imported}}` directly in place of renaming to `{{local}}`',
                    aliasedExport: 'Declare `{{exported}}` directly in place of renaming `{{local}}` on export',
                    aliasedField: 'Bind field `{{key}}` as `{{key}}` or read from object in place of renaming to `{{local}}`',
                },
            },
            createOnce: (context) => ({
                ImportDeclaration: ({ specifiers }) =>
                    specifiers
                        .filter((node): node is ESTree.ImportSpecifier => node.type === 'ImportSpecifier' && bindable(nameOf(node.imported)) && nameOf(node.imported) !== node.local.name && !context.sourceCode.getScope(node).set.has(nameOf(node.imported)))
                        .forEach((node) => context.report({ node, messageId: 'aliasedImport', data: { imported: nameOf(node.imported), local: node.local.name } })),
                ExportNamedDeclaration: ({ specifiers }) => specifiers.filter(({ local, exported }) => bindable(nameOf(exported)) && nameOf(local) !== nameOf(exported)).forEach((node) => context.report({ node, messageId: 'aliasedExport', data: { local: nameOf(node.local), exported: nameOf(node.exported) } })),
                'ObjectPattern > Property[computed=false][shorthand=false]': (node: (ESTree.BindingProperty | ESTree.AssignmentTargetPropertyProperty) & { readonly parent: ESTree.ObjectPattern }) =>
                    Option.all({
                        key: Option.filter(keyOf(node.key), bindable),
                        local: Match.value(node.value).pipe(
                            Match.when({ type: 'Identifier' }, ({ name }) => name),
                            Match.when({ type: 'AssignmentPattern', left: { type: 'Identifier' } }, ({ left }) => left.name),
                            Match.option,
                        ),
                    }).pipe(
                        Option.filter(({ key, local }) => local !== key),
                        Option.let('scope', () => context.sourceCode.getScope(node)),
                        Option.let('discarded', ({ local, scope }) => node.parent.properties.some(({ type }) => type === 'RestElement') && Option.exists(Option.fromNullishOr(scope.set.get(local)), ({ references }) => references.every((reference) => !reference.isRead()))),
                        Option.filter(
                            ({ key, local, scope, discarded }) =>
                                !discarded &&
                                !(/^[a-z][a-zA-Z\d]*$/u.test(local) && !/^[a-z][a-zA-Z\d]*$/u.test(key)) &&
                                !scope.through.some(({ identifier }) => identifier.name === key) &&
                                !context.sourceCode.scopeManager.scopes.some(
                                    (held) =>
                                        held.block.range[0] <= node.range[0] &&
                                        node.range[1] <= held.block.range[1] &&
                                        (held.set.get(key)?.defs ?? []).some(
                                            ({ type, name, node: declared, parent }) =>
                                                (held === scope || type === 'FunctionName' || name.range[1] <= node.range[0]) &&
                                                !['TSTypeAliasDeclaration', 'TSInterfaceDeclaration', 'TSTypeParameter'].includes(declared.type) &&
                                                !(declared.type === 'ImportSpecifier' && declared.importKind === 'type') &&
                                                !(parent?.type === 'ImportDeclaration' && parent.importKind === 'type'),
                                        ),
                                ),
                        ),
                        Option.match({ onNone: Function.constVoid, onSome: ({ key, local }) => context.report({ node, messageId: 'aliasedField', data: { key, local } }) }),
                    ),
            }),
        }),
        'no-disable-directive': defineRule({
            meta: { messages: { disableDirective: 'Fix diagnostic at its source in place of disabling checks' } },
            createOnce: (context) => ({
                Program: () =>
                    context.sourceCode
                        .getAllComments()
                        .filter((comment) => /(?:\b(?:eslint|oxlint)-disable|(?<!\w)@ts-(?:ignore|nocheck))\b/u.test(comment.value) || (!context.filename.endsWith('.test-d.ts') && /(?<!\w)@ts-expect-error\b/u.test(comment.value)))
                        .forEach((comment) => context.report({ loc: comment.loc, messageId: 'disableDirective' })),
            }),
        }),
        'no-error-reporter-field': defineRule({
            meta: { messages: { errorReporterField: 'Declare `ErrorReporter` member as prototype getter `override get [ErrorReporter.*]()` in place of instance field' } },
            createOnce: (context) => ({
                'PropertyDefinition[static=false][computed=true]': (node: ESTree.PropertyDefinition) =>
                    Option.liftPredicate(node, ({ key }) => fromEffect(context.sourceCode, key, { module: 'ErrorReporter', members: ['severity', 'ignore', 'attributes'] })).pipe(Option.match({ onNone: Function.constVoid, onSome: (held) => context.report({ node: held, messageId: 'errorReporterField' }) })),
            }),
        }),
        'no-eval-worker': defineRule({
            meta: { messages: { noEvalWorker: 'Pass worker module file or use `effect/workers` in place of `new Worker(..., { eval: true })`' } },
            createOnce: (context) => ({
                "NewExpression:matches([callee.name='Worker'], [callee.computed=false][callee.property.name='Worker']) > ObjectExpression.arguments:nth-child(2) > Property:not([computed=true], [value.raw='false']):matches([key.name='eval'], [key.value='eval'])": (node) =>
                    context.report({ node, messageId: 'noEvalWorker' }),
            }),
        }),
        'no-forbidden-encoding-prose': defineRule({
            meta: { messages: { forbiddenEncoding: 'Use `SchemaGetter.forbiddenEncoding` in place of `SchemaGetter.forbidden(...)` on `encode`' } },
            createOnce: (context) => ({
                ':matches(CallExpression, NewExpression)': (node: ESTree.CallExpression | ESTree.NewExpression) =>
                    Option.liftPredicate(node.arguments, () =>
                        node.type === 'CallExpression'
                            ? fromEffect(context.sourceCode, node.callee, { module: 'Schema', members: ['decodeTo', 'decode', 'encodeTo', 'encode'] }) || fromEffect(context.sourceCode, node.callee, { module: 'SchemaTransformation' })
                            : fromEffect(context.sourceCode, node.callee, { module: 'SchemaTransformation', members: ['Transformation'] }),
                    ).pipe(
                        Option.flatMap((args) => Array.findFirst(args.slice(0, 2), (argument) => Option.isSome(propertyOf(argument, 'encode')))),
                        Option.flatMap((options) => propertyOf(options, 'encode')),
                        Option.filter((property) => property.value.type === 'CallExpression' && fromEffect(context.sourceCode, property.value.callee, { module: 'SchemaGetter', members: ['forbidden'] })),
                        Option.match({ onNone: Function.constVoid, onSome: (property) => context.report({ node: property.value, messageId: 'forbiddenEncoding' }) }),
                    ),
            }),
        }),
        'no-forbidden-layout': defineRule({
            meta: { messages: { forbiddenLayout: 'Remove `src/` and `internal/` directories, `index.ts` barrels, and `.(node|es5).test.ts` suffixes from `{{filename}}`' } },
            createOnce: (context) => ({
                before: () => {
                    const parts = context.filename.split(/[\\/]/u);
                    const base = parts.at(-1) ?? '';
                    return parts.slice(0, -1).some((part) => part === 'src' || part === 'internal') || base === 'index.ts' || /\.(?:node|es5)\.test\.ts$/u.test(base);
                },
                Program: (node) => context.report({ node, messageId: 'forbiddenLayout', data: { filename: context.filename } }),
            }),
        }),
        'no-forwarded-member': defineRule({
            meta: {
                messages: {
                    renamed: 'Declare `{{key}}` directly in place of exporting `{{value}}` under a second name',
                    reexported: 'Import `{{value}}` from its owning module where read in place of re-exporting as `{{key}}`',
                    forwarded: 'Read `{{value}}` from its owner in place of forwarding as `{{key}}`',
                },
            },
            createOnce: (context) => {
                const bound = new Set<string>();
                const report = (node: ESTree.ObjectProperty | ESTree.PropertyDefinition) =>
                    Option.all({
                        key: Option.filter(keyOf(node.key), isIdentifierName),
                        value: Option.fromNullishOr(node.value),
                        holder: Option.filter(
                            Option.fromNullishOr(node.type === 'Property' ? node.parent : node.parent.parent),
                            (holder) =>
                                !keysOf(holder).some(Predicate.not(isIdentifierName)) &&
                                !Match.value(outer(holder)).pipe(
                                    Match.when({ type: 'VariableDeclarator' }, (declarator) =>
                                        context.sourceCode
                                            .getDeclaredVariables(declarator)
                                            .flatMap(({ references }) => references)
                                            .some(({ identifier }) => identifier.parent.type === 'SpreadElement' || (identifier.parent.type === 'CallExpression' && identifier.parent.callee !== identifier)),
                                    ),
                                    Match.orElse(Function.constFalse),
                                ),
                        ),
                    }).pipe(
                        Option.bind('level', ({ holder }) => holderDepth(context.sourceCode, holder)),
                        Option.bind('root', ({ value }) =>
                            Option.fromNullishOr(context.sourceCode.getScope(value).references.find(({ identifier }) => identifier.range[0] === value.range[0])?.resolved).pipe(
                                Option.filter(({ scope, defs }) => defs.length > 0 && ['module', 'global'].includes(scope.type) && context.sourceCode.getTokens(value).every((token) => token.type !== 'Punctuator' || token.value === '.')),
                            ),
                        ),
                        Option.bind('messageId', ({ key, value, level, root }) =>
                            Match.value({ type: value.type, named: value.type === 'Identifier' && value.name === key, imported: root.defs.some(({ type }) => type === 'ImportBinding'), last: value.type === 'MemberExpression' && !value.computed && value.property.name === key }).pipe(
                                Match.when({ type: 'Identifier', imported: true, named: false }, () => Option.some('reexported')),
                                Match.when({ type: 'Identifier', imported: true }, () => Option.liftPredicate('reexported', () => node.type !== 'Property' || node.shorthand)),
                                Match.when({ type: 'Identifier', named: false }, () => Option.liftPredicate('renamed', () => !bound.has(key))),
                                Match.when({ type: 'MemberExpression', last: true }, () => Option.liftPredicate('forwarded', () => level === 0)),
                                Match.orElse(() => Option.none()),
                            ),
                        ),
                        Option.filter(({ messageId, key, holder }) =>
                            Match.value(outer(holder))
                                .pipe(
                                    Match.when({ type: 'Property', parent: { type: 'ObjectExpression' } }, (held) => held.parent.properties.flatMap((property) => (property !== held && property.type === 'Property' ? [property.value] : []))),
                                    Match.when({ type: Match.is('Program', 'ExportNamedDeclaration') }, () =>
                                        context.sourceCode.ast.body.flatMap((statement) => (statement.type === 'ExportNamedDeclaration' ? Option.toArray(Option.fromNullishOr(statement.declaration)) : [statement])).filter((statement) => statement.type === 'ClassDeclaration' && statement !== holder),
                                    ),
                                    Match.orElse(() => []),
                                )
                                .every((sibling) => messageId === 'forwarded' || !keysOf(sibling).includes(key)),
                        ),
                        Option.match({ onNone: Function.constVoid, onSome: ({ messageId, key, value }) => context.report({ node, messageId, data: { key, value: context.sourceCode.getText(value) } }) }),
                    );
                return {
                    Program: () => {
                        bound.clear();
                        context.sourceCode.scopeManager.scopes
                            .flatMap(({ type, variables }) => variables.filter(({ defs }) => type === 'global' || (type === 'module' && defs.some((definition) => definition.type === 'ImportBinding'))).map(({ name }) => name))
                            .forEach((name) => {
                                bound.add(name);
                            });
                    },
                    'Program:exit': () => {
                        bound.clear();
                    },
                    'ObjectExpression > Property[kind="init"][method=false][computed=false]': report,
                    'ClassBody > PropertyDefinition[static=true][computed=false]': report,
                };
            },
        }),
        'no-imperative': defineRule({
            meta: {
                messages: {
                    binding: 'Bind values with `const` from one expression, state threaded across statements becomes a fold, `Array.mapAccum`, or `Ref`',
                    loop: 'Replace loop with `Array` or `Iterator` traversal, `Array.mapAccum`, `Effect.forEach`, or `Stream`',
                    branch: 'Replace `else` branch with `Match` or union fold, `Option` or `Result` combinator, or record keyed by case',
                },
            },
            createOnce: (context) => ({
                'VariableDeclaration[kind="let"]': (node) => context.report({ node, messageId: 'binding' }),
                ':matches(ForStatement, ForInStatement, ForOfStatement, WhileStatement, DoWhileStatement)': (node) => context.report({ node, messageId: 'loop' }),
                'IfStatement > .alternate': (node) => context.report({ node, messageId: 'branch' }),
            }),
        }),
        'no-readonly-type-literal-wrapper': defineRule({
            meta: { fixable: 'code', messages: { redundantWrapper: 'Write `readonly` property modifiers directly on object type literal in place of `Readonly<{ ... }>`' } },
            createOnce: (context) => ({
                'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1] > TSTypeParameterInstantiation > TSTypeLiteral': (node: ESTree.TSTypeLiteral & { readonly parent: { readonly parent: ESTree.TSTypeReference } }) =>
                    context.report({
                        node: node.parent.parent,
                        messageId: 'redundantWrapper',
                        fix: (fixer) =>
                            node.members.some(({ type }) => type === 'TSMethodSignature')
                                ? []
                                : [
                                      fixer.removeRange([node.parent.parent.range[0], node.range[0]]),
                                      ...node.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')),
                                      fixer.removeRange([node.range[1], node.parent.parent.range[1]]),
                                  ],
                    }),
            }),
        }),
        'no-reexport-barrel': defineRule({
            meta: { messages: { reexportBarrel: 'Import symbols directly from owning modules in place of re-export barrels outside `.d.ts`' } },
            createOnce: (context) => ({
                ExportAllDeclaration: (node) => Option.liftPredicate(node, () => !/\.d\.[cm]?ts$/u.test(context.filename)).pipe(Option.match({ onNone: Function.constVoid, onSome: (held) => context.report({ node: held, messageId: 'reexportBarrel' }) })),
                ExportNamedDeclaration: (node) => Option.liftPredicate(node, ({ source }) => source !== null && !/\.d\.[cm]?ts$/u.test(context.filename)).pipe(Option.match({ onNone: Function.constVoid, onSome: (held) => context.report({ node: held, messageId: 'reexportBarrel' }) })),
            }),
        }),
        'no-single-use-declaration': defineRule({
            meta: {
                messages: {
                    singleUse: '`{{name}}` has one reader, move its body, type, or value into its reader',
                    hoisted: '`{{name}}` captures no enclosing binding, declare at module scope',
                },
            },
            createOnce: (context) => {
                const callable = (node: ESTree.Node | null): boolean =>
                    Match.value(node).pipe(
                        Match.when({ type: Match.is('ArrowFunctionExpression', 'FunctionExpression', 'FunctionDeclaration'), typeParameters: Predicate.isNullish }, Function.constTrue),
                        Match.when(
                            { type: 'CallExpression', arguments: [{ type: 'FunctionExpression' }] },
                            ({ callee, arguments: [generator] }) => callable(generator) && fromEffect(context.sourceCode, callee.type === 'CallExpression' ? callee.callee : callee, { module: 'Effect', members: ['fn', 'fnUntraced', 'fnUntracedEager'] }),
                        ),
                        Match.orElse(Function.constFalse),
                    );
                const report = (node: ESTree.Node, held: ESTree.Node | null, single: (scope: Scope, read: ESTree.Node) => boolean) => {
                    const free = Option.fromNullishOr(held).pipe(
                        Option.flatMapNullishOr((fn) => context.sourceCode.scopeManager.acquire(fn)),
                        Option.exists(
                            ({ type, block, through }) =>
                                type === 'function' &&
                                through.every(({ resolved }) => resolved === null || ['module', 'global'].includes(resolved.scope.type) || resolved.defs.some((definition) => definition.node === node)) &&
                                !context.sourceCode.getTokens(block).some((token) => token.type === 'PrivateIdentifier' || (block.type === 'ArrowFunctionExpression' && ['this', 'super'].includes(token.value))),
                        ),
                    );
                    context.sourceCode
                        .getDeclaredVariables(node)
                        .filter((variable) => variable.defs.length === 1 && variable.defs.every(({ type }) => type !== 'Parameter') && !isExported(variable))
                        .forEach((variable) =>
                            Array.matchLeft(
                                variable.references.filter(({ init }) => !init),
                                {
                                    onEmpty: () => Option.none<string>(),
                                    onNonEmpty: ({ identifier }, rest) =>
                                        Option.liftPredicate('singleUse', () => single(variable.scope, identifier) && Array.isReadonlyArrayEmpty(rest) && (identifier.range[0] < node.range[0] || identifier.range[0] >= node.range[1]) && Option.isNone(holderDepth(context.sourceCode, identifier))).pipe(
                                            Option.orElse(() => Option.liftPredicate('hoisted', () => free && !['module', 'global'].includes(variable.scope.type))),
                                        ),
                                },
                            ).pipe(Option.match({ onNone: Function.constVoid, onSome: (messageId) => context.report({ node: variable.identifiers[0] ?? node, messageId, data: { name: variable.name } }) })),
                        );
                };
                return {
                    ':not(ExportNamedDeclaration, ExportDefaultDeclaration) > FunctionDeclaration': (node: ESTree.Function) => report(node, node, () => callable(node)),
                    'Program > TSTypeAliasDeclaration': (node: ESTree.TSTypeAliasDeclaration) =>
                        report(
                            node,
                            null,
                            (scope, read) =>
                                scope.type === 'module' &&
                                !Array.zip(node.typeParameters?.params ?? [], read.parent?.type === 'TSTypeReference' ? (read.parent.typeArguments?.params ?? []) : []).some(
                                    ([{ name, constraint }, argument]) =>
                                        (context.sourceCode.scopeManager.acquire(node)?.set.get(name.name)?.references ?? []).some(
                                            ({ identifier: { parent } }) => (parent === node.typeAnnotation && constraint !== null) || (parent.parent?.type === 'TSConditionalType' && parent.parent.checkType === parent) || (parent.parent?.type === 'TSTypeOperator' && parent.parent.parent.type === 'TSMappedType'),
                                        ) && !(argument.type === 'TSTypeReference' && Option.exists(resolve(context.sourceCode, argument.typeName), ({ identifiers }) => identifiers[0]?.parent.type === 'TSTypeParameter')),
                                ),
                        ),
                    'Program > TSInterfaceDeclaration': (node: ESTree.TSInterfaceDeclaration) => report(node, null, (scope) => scope.type === 'module' && !context.sourceCode.getTokens(node.body).some(({ value }) => value === 'this')),
                    ':not(ExportNamedDeclaration) > VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator) => report(node, node.init, (scope) => callable(node.init) || (literal(node.init) && scope.type === 'module')),
                };
            },
        }),
        'no-trivial-const-alias': defineRule({
            meta: { messages: { trivialAlias: 'Reference `{{target}}` directly in place of alias `const {{alias}} = {{target}}`' } },
            createOnce: (context) => ({
                'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"][init.type="Identifier"]:not([id.typeAnnotation], [init.name=/^(?:Infinity|NaN|undefined)$/])': (declarator: ESTree.VariableDeclarator) =>
                    context.sourceCode
                        .getScope(declarator)
                        .references.filter(({ identifier, resolved }) => identifier === declarator.init && (resolved?.references.every((reference) => reference.init || !reference.isWrite()) ?? true))
                        .forEach(({ identifier }) => context.report({ node: declarator, messageId: 'trivialAlias', data: { alias: context.sourceCode.getText(declarator.id), target: context.sourceCode.getText(identifier) } })),
            }),
        }),
        'prefer-schema-opaque': defineRule({
            meta: { messages: { preferOpaque: 'Declare `{{name}}` as `Schema.Opaque` class in place of pairing struct schema with `typeof {{name}}.Type` or duplicate interface' } },
            createOnce: (context) => {
                const steps = ['annotate', 'brand', 'check', 'encodeKeys', 'mapFields'];
                const isStep = (node: ESTree.Node): boolean => node.type === 'CallExpression' && fromEffect(context.sourceCode, node.callee, { module: 'Schema', members: steps });
                const isStruct = (node: ESTree.Node): boolean =>
                    node.type === 'CallExpression' &&
                    (fromEffect(context.sourceCode, node.callee, { module: 'Schema', members: ['Struct', 'TaggedStruct', 'StructWithRest'] }) ||
                        (Option.exists(imported(context.sourceCode, node.callee), ({ source, name }) => ['effect', 'effect/Function'].includes(source) && name === 'pipe') && Array.matchLeft(node.arguments, { onEmpty: Function.constFalse, onNonEmpty: (schema, rest) => isStruct(schema) && rest.every(isStep) })) ||
                        (node.callee.type === 'MemberExpression' && !node.callee.computed && [...steps, 'pipe'].includes(node.callee.property.name) && isStruct(node.callee.object) && (node.callee.property.name !== 'pipe' || node.arguments.every(isStep))));
                const isPlain = (node: ESTree.Node | null) => node !== null && isStruct(node) && !Array.window(context.sourceCode.getTokens(node), 2).some(([token, next]) => token.value === 'suspend' && ['(', '<'].includes(next.value));
                const structs = new Set<string>();
                const report = (node: ESTree.Node, name: string) => Option.liftPredicate(name, (held) => structs.has(held)).pipe(Option.match({ onNone: Function.constVoid, onSome: () => context.report({ node, messageId: 'preferOpaque', data: { name } }) }));
                return {
                    Program: () => {
                        structs.clear();
                        (context.sourceCode.scopeManager.acquire(context.sourceCode.ast, true)?.variables ?? [])
                            .flatMap(({ name, defs: [definition] }) =>
                                Match.value(definition).pipe(
                                    Match.when({ node: { type: 'VariableDeclarator', init: isPlain } }, () => [name]),
                                    Match.when({ node: { type: 'ClassDeclaration' } }, ({ node: { body } }) =>
                                        body.body.flatMap((element) => (element.type === 'PropertyDefinition' && element.static && !element.computed && element.key.type === 'Identifier' && isPlain(element.value) ? [`${name}.${element.key.name}`] : [])),
                                    ),
                                    Match.orElse(() => []),
                                ),
                            )
                            .forEach((name) => {
                                structs.add(name);
                            });
                    },
                    'Program:exit': () => {
                        structs.clear();
                    },
                    'TSTypeQuery:not(TSTypeAliasDeclaration > TSUnionType > TSTypeQuery) > TSQualifiedName.exprName[right.name="Type"]': (node: ESTree.TSQualifiedName) => report(node.parent, context.sourceCode.getText(node.left)),
                    ':matches(Program, ExportNamedDeclaration) > TSInterfaceDeclaration': ({ id }: ESTree.TSInterfaceDeclaration) => report(id, id.name),
                };
            },
        }),
        'schema-issue-expected': defineRule({
            meta: {
                messages: {
                    leadingProse: 'Omit leading articles and `Expected` from schema `{{field}}` text `{{text}}`',
                    missingOptions: 'Pass enclosing `options` as third argument to `new SchemaIssue.InvalidValue(...)`',
                },
            },
            createOnce: (context) => {
                const checkOptions = (argument: ESTree.Node | undefined) =>
                    ['expected', 'message'].forEach((field) =>
                        propertyOf(argument, field).pipe(
                            Option.bind('text', (property) =>
                                Match.value(property.value).pipe(
                                    Match.when({ type: 'Literal', value: Predicate.isString }, ({ value }) => Option.some(value)),
                                    Match.when({ type: 'TemplateLiteral' }, ({ quasis }) => Option.fromNullishOr(quasis[0]?.value.cooked)),
                                    Match.orElse(() => Option.none<string>()),
                                ),
                            ),
                            Option.filter(({ text }) => /^(?:a|an|the|expected)\s+/iu.test(text)),
                            Option.match({ onNone: Function.constVoid, onSome: ({ value, text }) => context.report({ node: value, messageId: 'leadingProse', data: { field, text } }) }),
                        ),
                    );
                return {
                    CallExpression: (node) => Option.liftPredicate(node.arguments[1], () => fromEffect(context.sourceCode, node.callee, { module: 'Schema', members: ['makeFilter', 'isPattern', 'refine'] })).pipe(Option.match({ onNone: Function.constVoid, onSome: checkOptions })),
                    NewExpression: (node) =>
                        Option.liftPredicate(node, () => fromEffect(context.sourceCode, node.callee, { module: 'SchemaIssue', members: ['InvalidValue'] })).pipe(
                            Option.match({
                                onNone: Function.constVoid,
                                onSome: (held) => {
                                    checkOptions(held.arguments[0]);
                                    Option.liftPredicate(
                                        held,
                                        () =>
                                            held.arguments.length < 3 &&
                                            Array.unfold(
                                                Option.some(context.sourceCode.getScope(held)),
                                                Option.map((scope): readonly [Scope, Option.Option<Scope>] => [scope, Option.fromNullishOr(scope.upper)]),
                                            ).some((scope) => scope.type !== 'global' && (scope.set.get('options')?.defs.length ?? 0) > 0),
                                    ).pipe(Option.match({ onNone: Function.constVoid, onSome: (reported) => context.report({ node: reported, messageId: 'missingOptions' }) }));
                                },
                            }),
                        ),
                };
            },
        }),
        'seeded-property': defineRule({
            meta: {
                messages: {
                    propSeed: 'Set numeric `arbitrary.seed` in `.prop(...)` options',
                    fcAssertSeed: 'Set numeric `seed` in `fc.assert(...)` options',
                },
            },
            createOnce: (context) => ({
                before: () => /(?:^|[\\/])tests[\\/].+\.ts$/u.test(context.filename),
                CallExpression: (node) => {
                    Option.liftPredicate(node, ({ callee }) => callee.type === 'MemberExpression' && !callee.computed && callee.property.type === 'Identifier' && callee.property.name === 'prop').pipe(
                        Option.filter(
                            ({ arguments: args }) =>
                                !propertyOf(args[3], 'arbitrary').pipe(
                                    Option.flatMap(({ value }) => propertyOf(value, 'seed')),
                                    Option.exists(({ value }) => isNumeric(value)),
                                ),
                        ),
                        Option.match({ onNone: Function.constVoid, onSome: (held) => context.report({ node: held, messageId: 'propSeed' }) }),
                    );
                    Option.liftPredicate(node, ({ callee }) => callee.type === 'MemberExpression' && !callee.computed && callee.object.type === 'Identifier' && callee.object.name === 'fc' && callee.property.type === 'Identifier' && callee.property.name === 'assert').pipe(
                        Option.filter(({ arguments: args }) => !propertyOf(args[1], 'seed').pipe(Option.exists(({ value }) => isNumeric(value)))),
                        Option.match({ onNone: Function.constVoid, onSome: (held) => context.report({ node: held, messageId: 'fcAssertSeed' }) }),
                    );
                },
            }),
        }),
        'single-export': defineRule({
            meta: { messages: { multipleExports: 'Module already exports `{{first}}`, fold `{{name}}` under `{{first}}` or move to its own module' } },
            createOnce: (context) => {
                const schemaRooted = (node: ESTree.Node | null): boolean =>
                    Match.value(node).pipe(
                        Match.when({ type: 'CallExpression' }, ({ callee }) => schemaRooted(callee)),
                        Match.when({ type: Predicate.isString }, (held) => fromEffect(context.sourceCode, held, { module: 'Schema', members: ['Class', 'TaggedClass', 'Opaque'] })),
                        Match.orElse(Function.constFalse),
                    );
                return {
                    Program: ({ body }) => {
                        const exported = Array.dedupeWith(
                            body.flatMap(
                                Match.type<ESTree.Program['body'][number]>().pipe(
                                    Match.when({ type: 'ExportDefaultDeclaration' }, (node): readonly { readonly name: string; readonly node: ESTree.Node; readonly declared: Option.Option<ESTree.Node> }[] => [{ name: 'default', node, declared: Option.some(node.declaration) }]),
                                    Match.when({ type: 'ExportNamedDeclaration' }, (node) =>
                                        node.exportKind === 'type'
                                            ? []
                                            : [
                                                  ...node.specifiers.filter(({ exportKind }) => exportKind !== 'type').map((specifier) => ({ name: nameOf(specifier.exported), node: specifier, declared: resolve(context.sourceCode, specifier.local).pipe(Option.flatMapNullishOr(({ defs }) => defs[0]?.node)) })),
                                                  ...Option.toArray(Option.fromNullishOr(node.declaration)).flatMap((declaration) =>
                                                      context.sourceCode
                                                          .getDeclaredVariables(declaration)
                                                          .filter(({ scope }) => scope === context.sourceCode.getScope(node))
                                                          .flatMap(({ identifiers }) => identifiers)
                                                          .map((identifier) => ({ name: identifier.name, node: identifier, declared: Option.some<ESTree.Node>(declaration) })),
                                                  ),
                                              ],
                                    ),
                                    Match.orElse(() => []),
                                ),
                            ),
                            (left, right) => left.name === right.name,
                        );
                        Array.matchLeft(exported.every(({ declared }) => Option.exists(declared, (node) => node.type === 'ClassDeclaration' && schemaRooted(node.superClass))) ? [] : exported, {
                            onEmpty: Function.constVoid,
                            onNonEmpty: (first, rest) => rest.forEach(({ name, node }) => context.report({ node, messageId: 'multipleExports', data: { first: first.name, name } })),
                        });
                    },
                };
            },
        }),
    },
});
