import type { ComponentValue } from '@csstools/css-parser-algorithms';
import { isTokenDimension } from '@csstools/css-tokenizer';
import { type Predicate, Record, Schema } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_ISOLATED = { '/.*/': ['rem', 'rlh'] } as const;
const QUERY_AT_RULES = /^(?:media|container)$/iu;
const NEVER_MATCH = /(?!)/u;

const isPatternString = Schema.is(Values.PatternStringSchema);

// --- [MODELS] --------------------------------------------------------------------------

const PolicySchema = Schema.Record(Schema.String, Schema.Array(Schema.String)).check(Schema.makeFilter((table) => Record.keys(table).every(isPatternString), { expected: 'literal strings or valid /pattern/flags regular expressions as keys' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const compileEntries = (table: Record.ReadonlyRecord<string, readonly string[]>): readonly { readonly matchProp: Predicate.Predicate<string>; readonly units: ReadonlySet<string> }[] =>
    Record.toEntries(table).map(([pattern, units]) => ({ matchProp: Values.compileMatcher([pattern]), units: new Set(units.map((unit) => unit.toLowerCase())) }));

const buildPolicy = (entries: readonly { readonly matchProp: Predicate.Predicate<string>; readonly units: ReadonlySet<string> }[]) => {
    const cache = new Map<string, ReadonlySet<string>>();
    const allUnits = new Set(Iterator.from(entries).flatMap(({ units }) => units));
    const escaped = allUnits
        .values()
        .filter((unit) => unit.length > 0)
        .map((unit) => RegExp.escape(unit))
        .toArray();
    return {
        isEmpty: entries.length === 0 || allUnits.size === 0,
        allUnits,
        unitHint: escaped.length === 0 ? NEVER_MATCH : new RegExp(escaped.join('|'), 'iu'),
        unitsFor: (prop: string): ReadonlySet<string> =>
            cache.getOrInsertComputed(prop, (key) => {
                const matched = entries.filter(({ matchProp }) => matchProp(key));
                const [only] = matched;
                return matched.length === 1 && only !== undefined ? only.units : new Set(Iterator.from(matched).flatMap(({ units }) => units));
            }),
    };
};

const collectBannedDimensions = (nodes: readonly ComponentValue[], banned: ReadonlySet<string>): readonly { readonly unit: string; readonly start: number; readonly end: number }[] =>
    Values.collect(nodes, (node) =>
        Values.matchNode(node, {
            onFunction: (fn) => (fn.getName().toLowerCase() === 'url' ? { recurse: false } : {}),
            onToken: (token) => (isTokenDimension(token.value) && banned.has(token.value[4].unit.toLowerCase()) ? { emit: [{ unit: token.value[4].unit.toLowerCase(), ...Values.span(token) }], recurse: false } : {}),
            onOther: () => ({}),
        }),
    );

const reportHits = <M extends 'rejectedDecl' | 'rejectedQuery'>(hits: readonly { readonly unit: string; readonly start: number; readonly end: number }[], target: { readonly node: Declaration | AtRule; readonly message: M; readonly arg: string; readonly offset: number }) =>
    hits.map((hit) => ({ node: target.node, message: target.message, args: [hit.unit, target.arg] as const, span: { start: target.offset + hit.start, end: target.offset + hit.end } }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const shadowDomUnits = defineRule({
    name: 'rasm/shadow-dom-units',
    messages: {
        rejectedDecl: (unit: string, prop: string) => `Unexpected unit "${unit}" for property "${prop}"`,
        rejectedQuery: (unit: string, atRule: string) => `Unexpected root-relative unit "${unit}" in @${atRule} inside Shadow DOM stylesheet`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/:host' },
    primary: PolicySchema,
    secondary: {
        isolated: Schema.optionalKey(PolicySchema),
        ignoreProperties: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey),
        mode: Schema.optionalKey(Schema.Literals(['replace', 'merge'])),
    },
    prepare: (primary, secondary) => {
        const documentEntries = compileEntries(primary);
        const isolatedEntries = compileEntries(secondary.isolated ?? DEFAULT_ISOLATED);
        const isolatedPolicy = buildPolicy(isolatedEntries);
        return {
            documentPolicy: buildPolicy(documentEntries),
            shadowPolicy: secondary.mode === 'merge' ? buildPolicy([...documentEntries, ...isolatedEntries]) : isolatedPolicy,
            isolatedPolicy,
            ignoreProperty: Values.compileMatcher(secondary.ignoreProperties ?? []),
        };
    },
    check: ({ root, config }) => {
        const sheet = Sheet.index(root);
        const isShadow = sheet.hasShadowScope;
        const policy = isShadow ? config.shadowPolicy : config.documentPolicy;
        const declFindings = policy.isEmpty
            ? []
            : sheet.declarations
                  .filter((decl) => policy.unitHint.test(decl.value) && !config.ignoreProperty(decl.prop))
                  .flatMap((declaration) => {
                      const banned = policy.unitsFor(declaration.prop);
                      return banned.size === 0 ? [] : reportHits(collectBannedDimensions(Values.parseDecl(declaration), banned), { node: declaration, message: 'rejectedDecl', arg: declaration.prop, offset: Values.declarationOffset(declaration) });
                  });
        const queryFindings =
            isShadow && !config.isolatedPolicy.isEmpty
                ? sheet.atRules
                      .filter((atRule) => QUERY_AT_RULES.test(atRule.name) && config.isolatedPolicy.unitHint.test(atRule.params))
                      .flatMap((atRule) => reportHits(collectBannedDimensions(Values.parseParams(atRule), config.isolatedPolicy.allUnits), { node: atRule, message: 'rejectedQuery', arg: atRule.name, offset: Values.atRuleParamOffset(atRule) }))
                : [];
        return [...declFindings, ...queryFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { shadowDomUnits };
