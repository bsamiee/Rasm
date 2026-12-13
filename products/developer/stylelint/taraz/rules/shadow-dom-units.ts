import { Effect, Option, Record, Schema, SchemaGetter } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOCUMENT = { '/^(font|font-size|line-height)$/i': ['px'] } as const;
const ROOT_FONT_UNITS = ['rcap', 'rch', 'rem', 'rex', 'ric', 'rlh'] as const;
const QUERY_AT_RULES = new Set(['media', 'container']);

// --- [MODELS] --------------------------------------------------------------------------

const Table = Schema.Record(Schema.String, Schema.Array(Schema.String)).pipe(
    Schema.decodeTo(Schema.Array(Schema.Tuple([LintRule.Pattern, Schema.Array(Schema.String)])), {
        decode: SchemaGetter.transform((table) => Record.toEntries(Record.map(table, (units) => units.map((unit) => unit.toLowerCase())))),
        encode: SchemaGetter.forbidden(() => 'compiled unit policies keep no source'),
    }),
);
const documentDefault = Schema.decodeUnknownSync(Table)(DOCUMENT);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hits = (node: Declaration | AtRule, units: ReadonlySet<string>) => (units.size === 0 ? [] : Value.dimensions(Value.of(node), units).map(({ unit, span }) => ({ unit, span: Value.at(node, span) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const shadowDomUnits = LintRule.make(import.meta.url, {
    messages: {
        rejectedDecl: (unit: string, prop: string) => `Unexpected unit "${unit}" for property "${prop}"`,
        rejectedQuery: (unit: string, atRule: string) => `Unexpected unit "${unit}" in @${atRule} inside Shadow DOM stylesheet`,
    },
    primary: Table,
    options: {
        isolated: Table.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ '/.*/': ROOT_FONT_UNITS }))),
        ignoreProperties: LintRule.Patterns,
        mode: Schema.Literals(['replace', 'merge']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('replace' as const))),
    },
    check: ({ sheet, options: { isolated, ignoreProperties, mode }, primary }) => {
        const document = primary === true ? documentDefault : primary;
        const policy = sheet.shadow ? (mode === 'replace' ? isolated : [...document, ...isolated]) : document;
        const queryUnits = new Set(isolated.values().flatMap(([, units]) => units));
        const properties = new Map<string, ReadonlySet<string>>();
        return [
            ...sheet.declarations.flatMap((decl) => {
                const property = Option.getOrElse(Sheet.customProperty(decl), () => decl.prop.toLowerCase());
                const units = properties.getOrInsertComputed(property, (prop) => new Set(ignoreProperties(prop) ? [] : policy.values().flatMap(([matches, units]) => (matches(prop) ? units : []))));
                return hits(decl, units).map(({ unit, span }) => ({ node: decl, message: 'rejectedDecl' as const, args: [unit, decl.prop] as const, span }));
            }),
            ...(sheet.shadow ? sheet.atRules.filter((atRule) => QUERY_AT_RULES.has(atRule.name.toLowerCase())) : []).flatMap((atRule) => hits(atRule, queryUnits).map(({ unit, span }) => ({ node: atRule, message: 'rejectedQuery' as const, args: [unit, atRule.name] as const, span }))),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { shadowDomUnits };
