import type { ComponentValue } from '@csstools/css-parser-algorithms';
import { isTokenDimension } from '@csstools/css-tokenizer';
import { type Predicate, Record, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_ISOLATED = { '/.*/': ['rem', 'rlh'] } as const;
const QUERY_AT_RULES = /^(?:media|container)$/iu;
const NEVER_MATCH = /(?!)/u;

// --- [MODELS] --------------------------------------------------------------------------

const isPatternString = Schema.is(Values.PatternStringSchema);

const PolicySchema = Schema.Record(Schema.String, Schema.Array(Schema.String)).check(
    Schema.makeFilter((record) => Record.keys(record).every(isPatternString), {
        expected: 'record keys as literal strings or valid /pattern/flags regular expressions',
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildUnitHint = (units: Iterable<string>): RegExp => {
    const escaped = [...new Set(units)].filter((unit) => unit.length > 0).map((unit) => RegExp.escape(unit));
    return escaped.length === 0 ? NEVER_MATCH : new RegExp(escaped.join('|'), 'iu');
};

const compileEntries = (table: Record.ReadonlyRecord<string, readonly string[]>): readonly { readonly matchProp: Predicate.Predicate<string>; readonly units: ReadonlySet<string> }[] =>
    Record.toEntries(table).map(([pattern, units]) => ({
        matchProp: Values.compileMatcher([pattern]),
        units: new Set(units.map((unit) => unit.toLowerCase())),
    }));

const buildPolicy = (entries: readonly { readonly matchProp: Predicate.Predicate<string>; readonly units: ReadonlySet<string> }[]) => {
    const cache = new Map<string, ReadonlySet<string>>();
    const allUnits = entries.flatMap(({ units }) => [...units]);
    return {
        isEmpty: entries.length === 0 || allUnits.length === 0,
        unitHint: buildUnitHint(allUnits),
        unitsFor: (prop: string): ReadonlySet<string> =>
            cache.getOrInsertComputed(prop, (key) => {
                const matched = entries.filter(({ matchProp }) => matchProp(key));
                return matched.length === 1 && matched[0] !== undefined ? matched[0].units : new Set(matched.flatMap(({ units }) => [...units]));
            }),
    };
};

const collectBannedDimensions = (nodes: readonly ComponentValue[], banned: ReadonlySet<string>): readonly { readonly unit: string; readonly start: number; readonly end: number }[] =>
    Values.collect(nodes, (node) =>
        Values.matchNode(node, {
            onFunction: (fn) => (/^url$/iu.test(fn.getName()) ? { recurse: false } : {}),
            onToken: (token) => (isTokenDimension(token.value) && banned.has(token.value[4].unit.toLowerCase()) ? { emit: [{ unit: token.value[4].unit.toLowerCase(), ...Values.span(token) }], recurse: false } : {}),
            onOther: () => ({}),
        }),
    );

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
        const isolatedQueryUnits = new Set(isolatedEntries.flatMap(({ units }) => [...units]));
        return {
            documentPolicy: buildPolicy(documentEntries),
            shadowPolicy: buildPolicy(secondary.mode === 'merge' ? [...documentEntries, ...isolatedEntries] : isolatedEntries),
            isolatedQueryUnits,
            isolatedQueryHint: buildUnitHint(isolatedQueryUnits),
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
                      const hits = banned.size === 0 ? [] : collectBannedDimensions(Values.parseDecl(declaration), banned);
                      const offset = hits.length === 0 ? 0 : Values.declarationOffset(declaration);
                      return hits.map((hit) => ({ node: declaration, message: 'rejectedDecl' as const, args: [hit.unit, declaration.prop] as const, span: { start: offset + hit.start, end: offset + hit.end } }));
                  });

        const queryFindings =
            isShadow && config.isolatedQueryUnits.size > 0
                ? sheet.atRules
                      .filter((atRule) => QUERY_AT_RULES.test(atRule.name) && config.isolatedQueryHint.test(atRule.params))
                      .flatMap((atRule) => {
                          const offset = Values.atRuleParamOffset(atRule);
                          return collectBannedDimensions(Values.parse(atRule.params), config.isolatedQueryUnits).map((hit) => ({
                              node: atRule,
                              message: 'rejectedQuery' as const,
                              args: [hit.unit, atRule.name] as const,
                              span: { start: offset + hit.start, end: offset + hit.end },
                          }));
                      })
                : [];

        return [...declFindings, ...queryFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { shadowDomUnits };
