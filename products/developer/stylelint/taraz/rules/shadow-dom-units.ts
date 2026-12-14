import { Effect, Record, Schema, SchemaGetter } from 'effect';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [MODELS] --------------------------------------------------------------------------

const Table = Schema.Record(Schema.String, Schema.Array(Schema.String)).pipe(
    Schema.decodeTo(Schema.Array(Schema.Tuple([LintRule.Pattern, Schema.Array(Schema.String)])), {
        decode: SchemaGetter.transform((table) => Record.toEntries(Record.map(table, (units) => units.map((unit) => unit.toLowerCase())))),
        encode: SchemaGetter.forbidden(() => 'compiled unit policies keep no source'),
    }),
);
const documentDefault = Schema.decodeSync(Table)({ '/^(font|font-size|line-height)$/i': ['px'] });

// --- [COMPOSITION] ---------------------------------------------------------------------

const shadowDomUnits = LintRule.make(import.meta.url, {
    messages: {
        rejectedDecl: (unit: string, prop: string) => `Unexpected unit "${unit}" for property "${prop}"`,
        rejectedQuery: (unit: string, atRule: string) => `Unexpected unit "${unit}" in @${atRule} inside Shadow DOM stylesheet`,
    },
    primary: Table,
    options: {
        isolated: Table.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ '/.*/': ['rcap', 'rch', 'rem', 'rex', 'ric', 'rlh'] }))),
        ignoreProperties: LintRule.Patterns,
        mode: Schema.Literals(['replace', 'merge']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('replace' as const))),
    },
    check: ({ sheet, options: { isolated, ignoreProperties, mode }, primary, found }) => {
        const document = primary === true ? documentDefault : primary;
        const shadow = mode === 'replace' ? isolated : [...document, ...isolated];
        const queryUnits = new Set(isolated.flatMap(([, units]) => units));
        const rejected = (property: string): ReadonlySet<string> => new Set(ignoreProperties(property) ? [] : (sheet.shadow ? shadow : document).flatMap(([matches, units]) => (matches(property) ? units : [])));
        return Iterator.concat(
            sheet.properties.flatMap(([property, declarations]) => {
                const units = rejected(property);
                return units.size === 0
                    ? []
                    : declarations.flatMap((decl) =>
                          Value.of(decl)
                              .dimensions(units)
                              .map(({ unit, span }) => found('rejectedDecl', Value.of(decl).at(span), unit, decl.prop)),
                      );
            }),
            (sheet.shadow ? sheet.at('media', 'container') : []).flatMap((atRule) =>
                Value.of(atRule)
                    .dimensions(queryUnits)
                    .map(({ unit, span }) => found('rejectedQuery', Value.of(atRule).at(span), unit, atRule.name)),
            ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { shadowDomUnits };
