import { isAbsolute } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Array, Chunk, Effect, Match, MutableRef, Option, Predicate, Record, Result, Schema } from 'effect';
import { depsStore, init } from 'import-without-cache';
import MagicString from 'magic-string';
import { isReferenceIdentifier, ScopeTracker, ScopeTrackerImport, walk } from 'oxc-walker';
import { type ESTree, parseSync, type Plugin, type Rolldown } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

type MacroContext = { readonly id: string; readonly code: string; readonly plugin: Rolldown.TransformPluginContext };
type Load = (path: string) => Promise<Readonly<Record<string, unknown>>>;
type Binding = { readonly source: string; readonly imported: Option.Option<string> };
type Wrapper = Extract<ESTree.Node, { readonly type: (typeof WRAPPERS)[number] }>;
type Invocation = ESTree.CallExpression | ESTree.TaggedTemplateExpression;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT = /\.[cm]?[jt]sx?$/v;
const EXCLUDED = [/node_modules/v, /\.d\.[cm]?ts$/v];
const MACRO = { type: 'macro' };
const WRAPPERS = ['ParenthesizedExpression', 'TSAsExpression', 'TSSatisfiesExpression', 'TSNonNullExpression', 'TSTypeAssertion', 'TSInstantiationExpression'] as const;
const UNARY: Partial<Record<ESTree.UnaryOperator, (value: unknown) => unknown>> = {
    '-': (value) => (Predicate.isBigInt(value) ? -value : -Number(value)),
    '+': Number,
    '!': (value) => !value,
    '~': (value) => (Predicate.isBigInt(value) ? ~value : ~Number(value)),
    typeof: (value) => typeof value,
    void: () => undefined,
};

// --- [ERRORS] --------------------------------------------------------------------------

class MacroError extends Schema.TaggedError<MacroError>()('MacroError', {
    reason: Schema.TaggedUnion({
        Unresolved: { source: Schema.String },
        Missing: { name: Schema.String, source: Schema.String },
        Dynamic: { node: Schema.String },
        Unawaited: {},
        Unserializable: { kind: Schema.String },
        Reexported: { name: Schema.String },
        Failed: { cause: Schema.Defect() },
    }),
    at: Schema.Int,
}) {
    describe(): string {
        return Match.valueTags(this.reason, {
            Unresolved: ({ source }) => `macro module ${source} does not resolve`,
            Missing: ({ name, source }) => `macro module ${source} exports no ${name}`,
            Dynamic: ({ node }) => `${node} is not static, so the build cannot evaluate it`,
            Unawaited: () => 'macro returned a promise the call site does not await',
            Unserializable: ({ kind }) => `macro value of kind ${kind} has no source form`,
            Reexported: ({ name }) => `macro ${name} is exported as a binding, which only an export declaration carrying the macro attributes can do`,
            Failed: ({ cause }) => `macro failed: ${Predicate.isError(cause) ? (cause.stack ?? cause.message) : String(cause)}`,
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = (at: { readonly start: number }) => (reason: MacroError['reason']) => new MacroError({ reason, at: at.start });
const failed = (at: { readonly start: number }) => (cause: unknown) => fail(at)({ _tag: 'Failed', cause });
const nameOf = (node: ESTree.ModuleExportName | ESTree.ImportAttributeKey): string => (node.type === 'Literal' ? node.value : node.name);
const unwrap = (node: ESTree.Node): ESTree.Node => (WRAPPERS.some((type) => type === node.type) ? unwrap((node as Wrapper).expression) : node);
const mentions = (attributes: Readonly<Record<string, string>>) => new RegExp(`^${Record.collect(attributes, (key, value) => `(?=[\\s\\S]*?(?:^|[^\\w$])["']?${RegExp.escape(key)}["']?\\s*:\\s*["']${RegExp.escape(value)}["'])`).join('')}`, 'v');
const carries = (attributes: Readonly<Record<string, string>>) => (node: { readonly attributes: readonly ESTree.ImportAttribute[] }) =>
    Record.toEntries(attributes).every(([key, value]) => node.attributes.some((attribute) => nameOf(attribute.key) === key && attribute.value.value === value));
const native: Load = (path) =>
    isAbsolute(path)
        ? Promise.resolve(init({ skipNodeModules: true })).then(() => import(pathToFileURL(path).href, { with: { cache: 'no' } }))
        : import(path);

const serialize = (value: unknown, at: ESTree.Node): Result.Result<string, MacroError> =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (text) => Result.succeed(JSON.stringify(text))),
        Match.when(Predicate.isBigInt, (integer) => Result.succeed(`${integer}n`)),
        Match.when(Predicate.isNumber, (number) => Result.succeed(Object.is(number, -0) ? '-0' : String(number))),
        Match.when(Predicate.isRegExp, (pattern) => Result.succeed(`new RegExp(${JSON.stringify(pattern.source)}, ${JSON.stringify(pattern.flags)})`)),
        Match.when(Predicate.isDate, (date) => Result.succeed(`new Date(${date.getTime()})`)),
        Match.when(Predicate.isFunction, (fn) => Result.succeed(`(${fn.toString()})`)),
        Match.when(Predicate.isPromiseLike, () => Result.fail(fail(at)({ _tag: 'Unawaited' }))),
        Match.when(Predicate.isSymbol, () => Result.fail(fail(at)({ _tag: 'Unserializable', kind: 'symbol' }))),
        Match.when(
            (held: unknown): held is readonly unknown[] => globalThis.Array.isArray(held),
            (items) => Result.map(Result.all(items.map((item) => serialize(item, at))), (parts) => `[${parts.join(', ')}]`),
        ),
        Match.when(
            (held: unknown) => held instanceof Map,
            (map: Map<unknown, unknown>) => Result.map(serialize([...map], at), (entries) => `new Map(${entries})`),
        ),
        Match.when(
            (held: unknown) => held instanceof Set,
            (set: Set<unknown>) => Result.map(serialize([...set], at), (items) => `new Set(${items})`),
        ),
        Match.when(
            (held: unknown): held is ArrayBufferView & Iterable<number | bigint> => ArrayBuffer.isView(held) && !(held instanceof DataView),
            (view) => Result.map(serialize([...view], at), (items) => `new ${view.constructor.name}(${items})`),
        ),
        Match.when(
            (held: unknown): held is Readonly<Record<string, unknown>> => Predicate.isObject(held) && [Object.prototype, null].includes(Object.getPrototypeOf(held)),
            (record) => Result.map(Result.all(Record.collect(record, (key, item) => Result.map(serialize(item, at), (text) => `${JSON.stringify(key)}: ${text}`))), (entries) => `({ ${entries.join(', ')} })`),
        ),
        Match.when(Predicate.isObject, (object) => Result.fail(fail(at)({ _tag: 'Unserializable', kind: object.constructor?.name ?? 'object' }))),
        Match.orElse((primitive) => Result.succeed(String(primitive))),
    );

const expand = Effect.fnUntraced(function* (plugin: Rolldown.TransformPluginContext, { code, id, program, attributes, load }: { readonly code: string; readonly id: string; readonly program: ESTree.Program; readonly attributes: Readonly<Record<string, string>>; readonly load: Load }) {
    const marked = carries(attributes);
    const imports = program.body.filter((node): node is ESTree.ImportDeclaration => node.type === 'ImportDeclaration' && node.importKind !== 'type' && marked(node));
    const exports = program.body.filter((node): node is (ESTree.ExportNamedDeclaration & { readonly source: ESTree.StringLiteral }) | ESTree.ExportAllDeclaration => (node.type === 'ExportAllDeclaration' || (node.type === 'ExportNamedDeclaration' && node.source !== null)) && node.exportKind !== 'type' && marked(node));
    const modules = yield* Effect.forEach(Array.dedupeWith([...imports, ...exports], (left, right) => left.source.value === right.source.value), ({ source }) =>
        Effect.tryPromise({ try: () => plugin.resolve(source.value, id), catch: failed(source) }).pipe(
            Effect.flatMap((resolved) => (resolved === null ? Effect.fail(fail(source)({ _tag: 'Unresolved', source: source.value })) : Effect.succeed(resolved.id))),
            Effect.flatMap((path) => {
                const files = new Set([path]);
                return Effect.tryPromise({ try: () => depsStore.run(files, () => load(path)), catch: failed(source) }).pipe(
                    Effect.tap(() => Effect.sync(() => files.values().filter(isAbsolute).forEach((file) => plugin.addWatchFile(file)))),
                    Effect.map((namespace) => [source.value, namespace] as const),
                );
            }),
        ),
    ).pipe(Effect.map((entries) => new Map(entries)));
    const exported = (source: ESTree.StringLiteral, name: string) => Option.liftPredicate(modules.get(source.value) ?? {}, (namespace) => Record.has(namespace, name)).pipe(Option.map((namespace) => namespace[name]), Effect.fromOption, Effect.mapError(() => fail(source)({ _tag: 'Missing', name, source: source.value })));

    const declared = new Set<ESTree.Node>(imports);
    const tracker = new ScopeTracker({ preserveExitedScopes: true });
    walk(program, { scopeTracker: tracker });
    tracker.freeze();
    const edges = MutableRef.make(Chunk.empty<readonly [ESTree.Node, ESTree.Node | null]>());
    const references = MutableRef.make(Chunk.empty<readonly [ESTree.IdentifierReference, Binding]>());
    walk(program, {
        scopeTracker: tracker,
        enter(node: ESTree.Node, parent: ESTree.Node | null) {
            MutableRef.update(edges, Chunk.append([node, parent] as const));
            const skipped = node.type === 'ImportDeclaration' || exports.some((declaration) => declaration === node) || (node.type.startsWith('TS') && !WRAPPERS.some((type) => type === node.type));
            const bound = node.type === 'Identifier' && isReferenceIdentifier(node, parent, { mode: 'value' }) ? Option.liftPredicate(tracker.getDeclaration(node.name), (held) => held instanceof ScopeTrackerImport && declared.has(held.importNode)) : Option.none();
            Option.map(bound, (held) => {
                const specifier = (held as ScopeTrackerImport).node;
                MutableRef.update(references, Chunk.append([node as ESTree.IdentifierReference, { source: (held as ScopeTrackerImport).importNode.source.value, imported: Match.value(specifier).pipe(Match.discriminatorsExhaustive('type')({ ImportSpecifier: ({ imported }) => Option.some(nameOf(imported)), ImportDefaultSpecifier: () => Option.some('default'), ImportNamespaceSpecifier: () => Option.none() })) }] as const));
            });
            return skipped ? this.skip() : undefined;
        },
    });
    const parents = new Map(Chunk.toReadonlyArray(MutableRef.get(edges)));
    const bindings = new Map(Chunk.toReadonlyArray(MutableRef.get(references)));
    const path = (node: ESTree.Node): boolean => Match.value(unwrap(node)).pipe(Match.when({ type: 'Identifier' }, (identifier) => bindings.has(identifier as ESTree.IdentifierReference)), Match.when({ type: 'MemberExpression' }, ({ object }) => path(object)), Match.orElse(() => false));
    const encloses = (parent: ESTree.Node, node: ESTree.Node): boolean =>
        Match.value(parent).pipe(
            Match.when({ type: 'MemberExpression' }, ({ object }) => object === node),
            Match.when({ type: 'CallExpression' }, ({ callee }) => callee === node && path(node)),
            Match.when({ type: 'TaggedTemplateExpression' }, ({ tag }) => tag === node && path(node)),
            Match.when({ type: 'AwaitExpression' }, () => true),
            Match.orElse((held) => WRAPPERS.some((type) => type === held.type)),
        );
    const site = (node: ESTree.Node): ESTree.Node => Option.fromNullishOr(parents.get(node)).pipe(Option.filter((parent) => encloses(parent, node)), Option.match({ onNone: () => node, onSome: site }));
    const sites = Array.dedupe(Array.map(Array.fromIterable(bindings.keys()), site));
    const outermost = sites.filter((node) => !sites.some((other) => other !== node && other.start <= node.start && node.end <= other.end));

    const context: MacroContext = { id, code, plugin };
    const settle = (value: unknown, at: ESTree.Node) => Effect.tryPromise({ try: () => Promise.resolve(value), catch: failed(at) });
    const spread = (nodes: readonly (ESTree.Argument | ESTree.ArrayExpressionElement)[]) =>
        Effect.forEach(nodes, (node) =>
            node === null
                ? Effect.succeed([undefined])
                : node.type === 'SpreadElement'
                  ? evaluate(node.argument).pipe(
                        Effect.filterOrFail(Predicate.isIterable, () => fail(node)({ _tag: 'Dynamic', node: 'spread of a non-iterable value' })),
                        Effect.map((items) => [...items]),
                    )
                  : evaluate(node).pipe(Effect.map(Array.of)),
        ).pipe(Effect.map(Array.flatten));
    const invoke = (node: Invocation): Effect.Effect<unknown, MacroError> =>
        Effect.all([
            evaluate(node.type === 'CallExpression' ? node.callee : node.tag).pipe(Effect.filterOrFail(Predicate.isFunction, () => fail(node)({ _tag: 'Dynamic', node: 'call of a macro value that is not a function' }))),
            node.type === 'CallExpression'
                ? spread(node.arguments)
                : Effect.map(Effect.forEach(node.quasi.expressions, evaluate), (values) => [Object.freeze(Object.assign(node.quasi.quasis.map(({ value }) => value.cooked), { raw: node.quasi.quasis.map(({ value }) => value.raw) })), ...values]),
        ]).pipe(Effect.flatMap(([fn, args]) => Effect.try({ try: (): unknown => Reflect.apply(fn, context, args), catch: failed(node) })));
    const evaluate = (node: ESTree.Node): Effect.Effect<unknown, MacroError> =>
        Match.value(unwrap(node)).pipe(
            Match.when({ type: 'Identifier' }, (identifier) =>
                Option.fromUndefinedOr(bindings.get(identifier as ESTree.IdentifierReference)).pipe(
                    Option.match({
                        onNone: () => (identifier.name === 'undefined' ? Effect.undefined : Effect.fail(fail(identifier)({ _tag: 'Dynamic', node: `identifier ${identifier.name}` }))),
                        onSome: ({ source, imported }) =>
                            Option.match(imported, {
                                onNone: () => Effect.succeed(modules.get(source)),
                                onSome: (name) => exported(Option.getOrThrow(Array.findFirst(imports, (declaration) => declaration.source.value === source)).source, name),
                            }),
                    }),
                ),
            ),
            Match.when({ type: 'Literal', regex: Predicate.isObject }, ({ regex }) => Effect.succeed(new RegExp(regex.pattern, regex.flags))),
            Match.when({ type: 'Literal' }, ({ value }) => Effect.succeed<unknown>(value)),
            Match.when({ type: 'TemplateLiteral' }, ({ quasis, expressions }) => Effect.map(Effect.forEach(expressions, evaluate), (values) => String.raw({ raw: quasis.map(({ value }) => value.cooked ?? value.raw) }, ...values))),
            Match.when({ type: 'ArrayExpression' }, ({ elements }) => spread(elements)),
            Match.when({ type: 'ObjectExpression' }, ({ properties }) =>
                Effect.forEach(properties, (property) =>
                    property.type === 'SpreadElement'
                        ? Effect.map(evaluate(property.argument), (value) => Record.toEntries(Predicate.isObject(value) ? { ...value } : {}))
                        : property.kind === 'init' && !property.method
                          ? Effect.all([property.computed ? Effect.map(evaluate(property.key), String) : Effect.succeed(property.key.type === 'Literal' ? String(property.key.value) : 'name' in property.key ? property.key.name : ''), evaluate(property.value)]).pipe(Effect.map((entry) => [entry]))
                          : Effect.fail(fail(property)({ _tag: 'Dynamic', node: `${property.kind} property` })),
                ).pipe(Effect.map((entries) => Object.fromEntries(Array.flatten(entries)))),
            ),
            Match.when({ type: 'UnaryExpression' }, (unary) =>
                Option.fromUndefinedOr(UNARY[unary.operator]).pipe(
                    Option.match({ onNone: () => Effect.fail(fail(unary)({ _tag: 'Dynamic', node: `${unary.operator} operator` })), onSome: (apply) => Effect.map(evaluate(unary.argument), apply) }),
                ),
            ),
            Match.when({ type: 'MemberExpression' }, (member) =>
                Effect.all([evaluate(member.object), member.computed ? evaluate(member.property) : member.property.type === 'Identifier' ? Effect.succeed(member.property.name) : Effect.fail(fail(member)({ _tag: 'Dynamic', node: 'private member' }))]).pipe(
                    Effect.flatMap(([object, key]) =>
                        Predicate.isNullish(object)
                            ? member.optional
                                ? Effect.undefined
                                : Effect.fail(fail(member)({ _tag: 'Dynamic', node: `member ${String(key)} of ${String(object)}` }))
                            : Effect.succeed<unknown>(Reflect.get(Object(object), Predicate.isSymbol(key) ? key : String(key))),
                    ),
                ),
            ),
            Match.when({ type: 'CallExpression' }, (call) => (path(call.callee) ? invoke(call) : Effect.fail(fail(call)({ _tag: 'Dynamic', node: 'call of a value no macro import names' }))).pipe(Effect.filterOrFail(Predicate.not(Predicate.isPromiseLike), () => fail(call)({ _tag: 'Unawaited' })))),
            Match.when({ type: 'TaggedTemplateExpression' }, (tagged) => (path(tagged.tag) ? invoke(tagged) : Effect.fail(fail(tagged)({ _tag: 'Dynamic', node: 'tag no macro import names' }))).pipe(Effect.filterOrFail(Predicate.not(Predicate.isPromiseLike), () => fail(tagged)({ _tag: 'Unawaited' })))),
            Match.when({ type: 'AwaitExpression' }, ({ argument }) =>
                Match.value(unwrap(argument)).pipe(
                    Match.when({ type: Match.is('CallExpression', 'TaggedTemplateExpression') }, (inner) => (path(inner.type === 'CallExpression' ? inner.callee : inner.tag) ? invoke(inner) : evaluate(inner))),
                    Match.orElse(evaluate),
                    Effect.flatMap((value) => settle(value, argument)),
                ),
            ),
            Match.orElse((other) => Effect.fail(fail(other)({ _tag: 'Dynamic', node: other.type }))),
        );

    const replacements = yield* Effect.forEach(outermost, (node) =>
        evaluate(node).pipe(
            Effect.flatMap((value) => Effect.fromResult(serialize(value, node))),
            Effect.flatMap((text) =>
                Option.fromNullishOr(parents.get(node)).pipe(
                    Option.match({
                        onNone: () => Effect.succeed(text),
                        onSome: (parent) =>
                            Match.value(parent).pipe(
                                Match.when({ type: 'Property', shorthand: true }, ({ key }) => Effect.succeed(`${nameOf(key as ESTree.IdentifierName)}: ${text}`)),
                                Match.when({ type: 'ExpressionStatement' }, () => Effect.succeed(`;${text}`)),
                                Match.when({ type: 'ExportSpecifier' }, ({ exported }) => Effect.fail(fail(node)({ _tag: 'Reexported', name: nameOf(exported) }))),
                                Match.orElse(() => Effect.succeed(text)),
                            ),
                    }),
                ),
            ),
            Effect.map((text) => [node, text] as const),
        ),
    );
    const forwarded = yield* Effect.forEach(exports, (declaration) =>
        Effect.forEach(
            declaration.type === 'ExportNamedDeclaration'
                ? declaration.specifiers.map((specifier) => ({ name: code.slice(specifier.exported.start, specifier.exported.end), value: exported(declaration.source, nameOf(specifier.local)) }))
                : Option.match(Option.fromNullishOr(declaration.exported), {
                      onSome: (name) => [{ name: code.slice(name.start, name.end), value: Effect.succeed<unknown>(modules.get(declaration.source.value)) }],
                      onNone: () => Record.keys(modules.get(declaration.source.value) ?? {}).filter((name) => name !== 'default').map((name) => ({ name: JSON.stringify(name), value: exported(declaration.source, name) })),
                  }),
            ({ name, value }, index) => value.pipe(Effect.flatMap((held) => Effect.fromResult(serialize(held, declaration))), Effect.map((text) => `const __macro_${declaration.start}_${index} = ${text};\nexport { __macro_${declaration.start}_${index} as ${name} };`)),
        ).pipe(Effect.map((lines) => [declaration, lines.join('\n')] as const)),
    );
    const source = new MagicString(code);
    imports.forEach(({ start, end }) => source.remove(start, end));
    [...forwarded, ...replacements].forEach(([{ start, end }, text]) => source.overwrite(start, end, text));
    return { code: source.toString(), map: source.generateMap({ hires: 'boundary', source: id, includeContent: true }) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const macros = ({ attributes = MACRO, load = native }: { readonly attributes?: Readonly<Record<string, string>>; readonly load?: Load } = {}): Plugin => ({
    name: '@rasm/vite/macros',
    enforce: 'pre',
    sharedDuringBuild: true,
    transform: {
        filter: { id: { include: [SCRIPT], exclude: EXCLUDED }, code: mentions(attributes) },
        handler(code, id, { ast }) {
            return expand(this, { code, id, program: ast ?? parseSync(id, code).program, attributes, load }).pipe(
                Effect.result,
                Effect.runPromise,
                (outcome) => outcome.then(Result.match({ onSuccess: (expanded) => expanded, onFailure: (error) => this.error(error.describe(), error.at) })),
            );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export type { MacroContext };
export { macros };
