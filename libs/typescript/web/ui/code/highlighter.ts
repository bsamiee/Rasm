import type { Grammar, LanguageRegistration, RegexEngine, ThemeRegistration, ThemeRegistrationResolved } from '@shikijs/primitive';
import type { StateStack } from '@shikijs/primitive/textmate';
import { Array, Cache, Context, Duration, Effect, Equal, Exit, Function, Iterable, Layer, MutableRef, Option, Order, Record, Schema, Scope, String, Struct } from 'effect';
import type { RpcClient, RpcServer } from 'effect/rpc';
import { Ansi } from '#/code/ansi';
import { CodeLine } from '#/code/line';
import { UiError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const BRACKET = /(?<bracket>[\(\)\[\]\{\}])/v;

const BLANK = /^\s*$/v;

const empty = CodeLine.fromText('');

const scopes: Record.ReadonlyRecord<Exclude<(typeof CodeLine.Role)['Type'], 'bracket'>, readonly string[]> = {
    comment: ['comment', 'punctuation.definition.comment', 'string.quoted.docstring', 'string.quoted.docstring punctuation.definition.string', 'string.comment'],
    keyword: ['keyword', 'storage', 'variable.language', 'keyword.operator.new', 'keyword.operator.expression', 'keyword.operator.logical.python', 'keyword.operator.word', 'keyword.operator.wordlike', 'punctuation.definition.keyword', 'keyword.other.important'],
    operator: ['keyword.operator', 'storage.type.function.arrow', 'storage.modifier.reference', 'storage.modifier.pointer', 'punctuation.accessor.optional', 'punctuation.separator.pipe', 'keyword.other.arrow'],
    punctuation: ['punctuation', 'meta.brace', 'meta.delimiter', 'keyword.operator.type.annotation', 'keyword.operator.key-value', 'keyword.operator.namespace', 'fenced_code.block.language'],
    string: ['string', 'punctuation.definition.string', 'storage.type.string', 'markup.inline.raw', 'markup.fenced_code.block', 'constant.other.symbol', 'support.constant.font-name'],
    escape: ['constant.character.escape', 'constant.character.entity', 'punctuation.definition.template-expression', 'punctuation.section.embedded', 'punctuation.definition.interpolation', 'constant.other.placeholder', 'constant.character.format.placeholder'],
    regexp: ['string.regexp', 'string.regexp punctuation.definition.string', 'string.regexp punctuation.definition.group', 'string.regexp keyword.operator', 'string.regexp keyword.control', 'string.regexp keyword.other', 'string.regexp constant.other.character-class'],
    number: ['constant.numeric', 'constant.numeric storage.type.numeric', 'keyword.other.unit', 'constant.other.color', 'constant.other.color punctuation', 'constant.other.timestamp', 'constant.other.offset'],
    constant: ['constant.language', 'variable.other.enummember', 'constant.other.caps', 'entity.name.constant', 'support.constant'],
    type: ['entity.name.type', 'entity.other.inherited-class', 'support.type', 'support.class', 'entity.name.namespace', 'entity.name.scope-resolution', 'storage.type.primitive', 'storage.type.built-in', 'storage.type.numeric', 'keyword.type', 'new.expr entity.name.function'],
    function: ['entity.name.function', 'support.function', 'meta.function-call.generic', 'variable.function', 'entity.name.command'],
    macro: [
        'entity.name.function.macro',
        'entity.name.function.preprocessor',
        'support.macro',
        'meta.preprocessor',
        'keyword.control.directive',
        'entity.name.function.decorator',
        'meta.decorator',
        'punctuation.decorator',
        'punctuation.definition.decorator',
        'storage.modifier.attribute',
        'keyword.control.at-rule',
        'keyword.control.at-rule punctuation',
    ],
    variable: ['variable', 'meta.definition.variable', 'punctuation.definition.variable'],
    property: ['variable.other.property', 'variable.other.object.property', 'support.type.property-name', 'support.type.vendored.property-name', 'support.variable.property', 'meta.object-literal.key', 'variable.other.member', 'variable.other.key', 'entity.name.tag.yaml', 'variable.css', 'variable.argument.css'],
    attribute: ['entity.other.attribute-name', 'entity.other.attribute-name punctuation'],
    tag: ['entity.name.tag', 'support.class.component'],
    heading: ['markup.heading', 'entity.name.section', 'support.type.property-name.table', 'markup.heading punctuation'],
    emphasis: ['markup.italic', 'markup.italic punctuation'],
    strong: ['markup.bold', 'markup.bold punctuation'],
    link: ['markup.underline.link', 'string.other.link', 'constant.other.reference.link'],
    inserted: ['markup.inserted', 'markup.inserted punctuation', 'meta.diff.header.to-file', 'meta.diff.header.to-file punctuation'],
    deleted: ['markup.deleted', 'markup.deleted punctuation', 'meta.diff.header.from-file', 'meta.diff.header.from-file punctuation'],
    changed: ['markup.changed', 'markup.changed punctuation', 'meta.diff.range', 'meta.diff.range punctuation'],
};

const roles = Struct.keys(scopes);

const encodeRole = (index: number) => `#${index.toString(16).padStart(6, '0')}`;

const theme = { name: 'roles', type: 'light', fg: encodeRole(0), bg: '#ffffff', settings: [{ settings: { foreground: encodeRole(0), background: '#ffffff' } }, ...roles.map((role, index) => ({ scope: [...scopes[role]], settings: { foreground: encodeRole(index + 1) } }))] } satisfies ThemeRegistrationResolved;

// --- [TYPES] ---------------------------------------------------------------------------

type Line = typeof CodeLine.Type;

type Role = (typeof CodeLine.Role)['Type'];

type Segment = readonly [text: string, role: Role | undefined];

const Change = Schema.Struct({ prefixLength: Schema.Natural, suffixLength: Schema.Natural, lines: Schema.Array(CodeLine) });

type TokenizedLine<State> = { readonly startState: State; readonly line: Line; readonly endState: State };

type Options = { readonly grammars?: Record.ReadonlyRecord<string, () => Promise<{ readonly default: LanguageRegistration[] }>> | undefined; readonly engine?: (() => Promise<RegexEngine>) | undefined; readonly tokenizeTimeLimit?: Duration.Input | undefined };

class CodeHighlighter extends Context.Service<CodeHighlighter, { readonly highlight: (language: string, code: string) => Effect.Effect<readonly Line[], UiError> }>()('@rasm/web-ui/code/highlighter/CodeHighlighter') {
    static readonly layer = (options: Options = {}): Layer.Layer<CodeHighlighter> => Layer.effect(this, make(options));

    static readonly layerWorker: Layer.Layer<CodeHighlighter, never, RpcClient.Protocol> = Layer.effect(
        this,
        Effect.gen(function* () {
            const context = yield* Effect.context<RpcClient.Protocol | Scope.Scope>();
            const connectedClient = yield* Effect.flatMap(workerProtocol, ({ RpcClient: client, group }) => client.make(group)).pipe(Effect.provideContext(context), Effect.cachedWithTTL(timeToLive));
            const results = new Map<string, { readonly code: string; readonly lines: readonly Line[] }>();
            return {
                highlight: Effect.fnUntraced(function* (language: string, code: string) {
                    const { change } = yield* connectedClient;
                    const previous = results.get(language) ?? { code: '', lines: [empty] };
                    const { prefixLength, suffixLength, lines } = yield* change({ language, previous: previous.code, code }).pipe(Effect.catchTag('RpcClientError', (cause) => Effect.fail(UiError.of({ _tag: 'Missing' }, language, cause))));
                    const next = [...previous.lines.slice(0, prefixLength), ...lines, ...previous.lines.slice(previous.lines.length - suffixLength)];
                    results.set(language, { code, lines: next });
                    return next;
                }),
            };
        }),
    );

    static readonly serve: Layer.Layer<never, never, CodeHighlighter | RpcServer.Protocol> = Layer.unwrap(
        Effect.gen(function* () {
            const { RpcServer: server, group } = yield* Effect.orDie(workerProtocol);
            const { highlight } = yield* CodeHighlighter;
            const change = ({ language, previous, code }: { readonly language: string; readonly previous: string; readonly code: string }) =>
                Effect.zipWith(highlight(language, previous), highlight(language, code), (before, after) => {
                    const sharedLength = Math.min(before.length, after.length);
                    const prefixLength = countMatches(sharedLength, (index) => before[index] === after[index]);
                    const suffixLength = countMatches(sharedLength - prefixLength, (index) => before.at(-1 - index) === after.at(-1 - index));
                    return { prefixLength, suffixLength, lines: after.slice(prefixLength, after.length - suffixLength) };
                });
            return server.layer(group).pipe(Layer.provide(group.toLayer(Effect.succeed({ change }))));
        }),
    );

    static readonly readTheme = (registration: ThemeRegistration): Effect.Effect<{ readonly foreground: string; readonly background: string; readonly roles: Record.ReadonlyRecord<Role, string> }, UiError> =>
        Effect.map(
            loadModule('@shikijs/primitive', () => import('@shikijs/primitive')),
            ({ normalizeTheme }) => {
                const { fg, bg, settings, colorReplacements = {} } = normalizeTheme(registration);
                const rules = settings.flatMap(({ scope = [], settings: { foreground } }) =>
                    Array.ensure(scope)
                        .flatMap(String.split(','))
                        .flatMap((selector) => Array.fromNullishOr(foreground).map((color) => ({ selector: selector.trim(), color }))),
                );
                const bySize = Array.sortWith(rules, ({ selector }) => selector.length, Order.Number).toReversed();
                const findColor = (scope: string) => Option.fromUndefinedOr(bySize.find(({ selector }) => selector !== '' && `${scope}.`.startsWith(`${selector}.`))?.color);
                const roleColors = Record.map(scopes, (names) =>
                    Array.findFirst(names, findColor).pipe(
                        Option.map((color) => colorReplacements[color.toLowerCase()] ?? color),
                        Option.getOrElse(() => fg),
                    ),
                );
                return { foreground: fg, background: bg, roles: { ...roleColors, bracket: roleColors.punctuation } };
            },
        );
}

class LineCache<State> {
    readonly #isSameState: (one: State, other: State) => boolean;
    #currentGeneration = new Map<string, readonly TokenizedLine<State>[]>();
    #previousGeneration = new Map<string, readonly TokenizedLine<State>[]>();

    constructor(isSameState: (one: State, other: State) => boolean) {
        this.#isSameState = isSameState;
    }

    set(text: string, tokenizedLine: TokenizedLine<State>): TokenizedLine<State> {
        this.#currentGeneration.set(text, [...(this.#currentGeneration.get(text) ?? []), tokenizedLine]);
        return tokenizedLine;
    }

    evict(lines: number): void {
        const isStale = this.#currentGeneration.size > 2 * lines;
        this.#previousGeneration = isStale ? this.#currentGeneration : this.#previousGeneration;
        this.#currentGeneration = isStale ? new Map<string, readonly TokenizedLine<State>[]>() : this.#currentGeneration;
    }

    get(text: string, state: State): Option.Option<TokenizedLine<State>> {
        const findEntry = (entries: readonly TokenizedLine<State>[] = []) => Array.findFirst(entries, ({ startState }) => this.#isSameState(startState, state));
        return Option.orElse(findEntry(this.#currentGeneration.get(text)), () => Option.map(findEntry(this.#previousGeneration.get(text)), (tokenizedLine) => this.set(text, tokenizedLine)));
    }
}

// --- [LOADING] -------------------------------------------------------------------------

const loadModule = <A>(subject: string, module: () => Promise<A>): Effect.Effect<A, UiError> => Effect.tryPromise({ try: module, catch: UiError.from({ _tag: 'Missing' }, subject) });

const timeToLive = <A, E>(exit: Exit.Exit<A, E>) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

const workerProtocol = Effect.map(
    loadModule('effect/rpc', () => import('effect/rpc')),
    ({ Rpc, RpcClient, RpcGroup, RpcServer }) => ({ RpcClient, RpcServer, group: RpcGroup.make(Rpc.make('change', { payload: { language: Schema.String, previous: Schema.String, code: Schema.String }, success: Change, error: UiError })) }),
);

// --- [LINES] ---------------------------------------------------------------------------

const countMatches = (count: number, test: (index: number) => boolean): number =>
    Option.getOrElse(
        Array.findFirstIndex(Array.makeBy(count, test), (equal) => !equal),
        () => count,
    );

const createLine = (segments: readonly Segment[]): Line => {
    const [, segmentsWithRole] = Array.mapAccum<Segment[1], Segment, Segment>(
        segments.filter(([text]) => text !== ''),
        undefined,
        (before, [text, role]) => {
            const inheritedRole = before === 'bracket' ? undefined : before;
            const effectiveRole = BLANK.test(text) ? inheritedRole : role;
            return [effectiveRole, [text, effectiveRole]];
        },
    );
    const runs = Iterable.groupWith(segmentsWithRole, ([, left], [, right]) => left === right && left !== 'bracket');
    const line = Array.fromIterable(runs).map((segmentRun): Line[number] => {
        const [[, role]] = segmentRun;
        const text = segmentRun.map(([segment]) => segment).join('');
        return role === undefined ? [text] : [text, role];
    });
    return line.length === 0 ? empty : line;
};

const createTokenizer = <State>({ initialState, isSameState, tokenizeLine }: { readonly initialState: State; readonly isSameState: (one: State, other: State) => boolean; readonly tokenizeLine: (text: string, startState: State) => TokenizedLine<State> }) => {
    const cache = new LineCache(isSameState);
    return (code: string): readonly Line[] => {
        const [, lines] = Array.mapAccum(CodeLine.splitLines(code), initialState, (state, text) => {
            const { line, endState } = text === '' ? { line: empty, endState: state } : Option.getOrElse(cache.get(text, state), () => cache.set(text, tokenizeLine(text, state)));
            return [endState, line];
        });
        cache.evict(lines.length);
        return lines;
    };
};

const openRegistry = Effect.fnUntraced(function* ({ engine = () => import('@shikijs/engine-javascript').then(({ createJavaScriptRegexEngine }) => createJavaScriptRegexEngine()), tokenizeTimeLimit = '500 millis' }: Omit<Options, 'grammars'>) {
    const [{ createShikiPrimitive }, { EncodedTokenMetadata, INITIAL }, regexes] = yield* Effect.all([loadModule('@shikijs/primitive', () => import('@shikijs/primitive')), loadModule('@shikijs/primitive/textmate', () => import('@shikijs/primitive/textmate')), loadModule('regular expressions', engine)], {
        concurrency: 'unbounded',
    });
    const compiledPatterns = MutableRef.make(0);
    const countingEngine: RegexEngine = {
        createString: (text) => regexes.createString(text),
        createScanner: (patterns) => {
            MutableRef.increment(compiledPatterns);
            return regexes.createScanner(patterns);
        },
    };
    const registry = createShikiPrimitive({ engine: countingEngine, themes: [theme], warnings: false });
    const rolesByColor = registry.setTheme(theme.name).colorMap.map((color) => roles[Number.parseInt(color.slice(1), 16) - 1]);
    const segments = (text: string, raw: Uint32Array) =>
        Array.makeBy(raw.length / 2, (index): readonly Segment[] => {
            const metadata = raw[2 * index + 1] ?? 0;
            const segment = text.slice(raw[2 * index], raw[2 * index + 2]);
            const role = rolesByColor[EncodedTokenMetadata.getForeground(metadata)];
            return EncodedTokenMetadata.containsBalancedBrackets(metadata) && EncodedTokenMetadata.getTokenType(metadata).valueOf() === 0 ? segment.split(BRACKET).map((part, partIndex) => [part, partIndex % 2 === 1 ? 'bracket' : role]) : [[segment, role]];
        }).flat();
    const getTokenizer = Function.memoize((grammar: Grammar) => {
        const tokenizeLine = (text: string, startState: StateStack): TokenizedLine<StateStack> => {
            const before = MutableRef.get(compiledPatterns);
            const { tokens, ruleStack, stoppedEarly } = grammar.tokenizeLine2(text, startState, Duration.toMillis(tokenizeTimeLimit));
            return stoppedEarly && MutableRef.get(compiledPatterns) > before ? tokenizeLine(text, startState) : { startState, line: createLine(segments(text, tokens)), endState: stoppedEarly ? startState : ruleStack };
        };
        return createTokenizer({ initialState: INITIAL, isSameState: (one: StateStack, other: StateStack) => one === other || one.equals(other), tokenizeLine });
    });
    return { registry, getTokenizer };
});

const make = Effect.fnUntraced(function* ({ grammars = {}, ...options }: Options) {
    const scope = yield* Effect.scope;
    const openedRegistry = yield* Effect.acquireRelease(openRegistry(options), ({ registry }) => Effect.sync(() => registry.dispose())).pipe(Scope.provide(scope), Effect.cachedWithTTL(timeToLive));
    const tokenizers: Record.ReadonlyRecord<string, Effect.Effect<{ readonly tokenize: ReturnType<typeof createTokenizer>; readonly embeds: boolean }, UiError>> = {
        ansi: Effect.map(
            loadModule('anser', () => import('anser')),
            ({ default: Anser }) => ({ tokenize: createTokenizer({ initialState: Ansi.initialStyle, isSameState: Equal.equals, tokenizeLine: Ansi.createReader(Anser) }), embeds: false }),
        ),
        ...Record.map(grammars, (grammar, language) =>
            Effect.zipWith(
                openedRegistry,
                loadModule(language, grammar),
                ({ registry, getTokenizer }, { default: registrations }) => {
                    registry.loadLanguageSync(registrations);
                    return { tokenize: getTokenizer(registry.getLanguage(language)), embeds: registrations.some(({ embeddedLangsLazy = [] }) => embeddedLangsLazy.length > 0) };
                },
                { concurrent: true },
            ),
        ),
    };
    const tokenizerCache = yield* Cache.makeWith((language: string) => Option.match(Record.get(tokenizers, language), { onNone: () => Effect.succeedNone, onSome: Effect.asSome }), { capacity: Number.POSITIVE_INFINITY, timeToLive });
    const loadEmbeddedLanguages = (language: string, code: string) =>
        Effect.flatMap(
            loadModule('@shikijs/core', () => import('@shikijs/core')),
            ({ guessEmbeddedLanguages }) => Effect.forEach(guessEmbeddedLanguages(code, language), (embeddedLanguage) => Cache.get(tokenizerCache, embeddedLanguage), { concurrency: 'unbounded', discard: true }),
        );
    return {
        highlight: Effect.fnUntraced(function* (language: string, code: string) {
            const tokenizer = yield* Cache.get(tokenizerCache, language.toLowerCase());
            yield* Option.exists(tokenizer, ({ embeds }) => embeds) ? loadEmbeddedLanguages(language, code) : Effect.void;
            return Option.match(tokenizer, { onNone: () => CodeLine.splitLines(code).map(CodeLine.fromText), onSome: ({ tokenize }) => tokenize(code) });
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodeHighlighter };
