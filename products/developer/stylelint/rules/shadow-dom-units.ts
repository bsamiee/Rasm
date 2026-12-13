import { Data, Effect, Function, Option, pipe, type Predicate, Record, Schema, Struct } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOCUMENT = { '/^(font|font-size|line-height)$/i': ['px'] } as const;
const QUERY_AT_RULES = new Set(['media', 'container']);

// --- [MODELS] --------------------------------------------------------------------------

const decodePattern = Schema.decodeUnknownOption(LintRule.Pattern);
const Table = Schema.Record(Schema.String, Schema.Array(Schema.String)).check(Schema.makeFilter((table) => Record.keys(table).every((key) => Option.isSome(decodePattern(key))), { expected: 'literal strings or valid /pattern/flags regular expressions as keys' }));

class Policy extends Data.Class<{ readonly entries: readonly { readonly matches: Predicate.Predicate<string>; readonly units: ReadonlySet<string> }[] }> {
    static of(table: Record.ReadonlyRecord<string, readonly string[]>): Policy {
        return new Policy({ entries: Record.toEntries(table).map(([pattern, units]) => ({ matches: Option.getOrElse(decodePattern(pattern), () => Function.constFalse), units: new Set(units.map((unit) => unit.toLowerCase())) })) });
    }

    merge(that: Policy): Policy {
        return new Policy({ entries: [...this.entries, ...that.entries] });
    }

    unitsOf(prop: string): ReadonlySet<string> {
        return new Set(this.entries.filter(({ matches }) => matches(prop)).flatMap(({ units }) => [...units]));
    }

    get units(): ReadonlySet<string> {
        return new Set(this.entries.flatMap(({ units }) => [...units]));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const MODES = {
    replace: (_document, isolated) => isolated,
    merge: (document, isolated) => document.merge(isolated),
} satisfies Record.ReadonlyRecord<string, (document: Policy, isolated: Policy) => Policy>;

const hits = (node: Declaration | AtRule, units: ReadonlySet<string>) => (units.size === 0 ? [] : Value.dimensions(Value.of(node), units).map(({ unit, span }) => ({ unit, span: Value.at(node, span) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const shadowDomUnits = LintRule.make({
    name: 'shadow-dom-units',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/:host',
    messages: {
        rejectedDecl: (unit: string, prop: string) => `Unexpected unit "${unit}" for property "${prop}"`,
        rejectedQuery: (unit: string, atRule: string) => `Unexpected root-relative unit "${unit}" in @${atRule} inside Shadow DOM stylesheet`,
    },
    primary: Table,
    options: {
        isolated: Table.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ '/.*/': ['rem', 'rlh'] }))),
        ignoreProperties: LintRule.Patterns,
        mode: Schema.Literals(Struct.keys(MODES)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('replace' as const))),
    },
    compile: ({ isolated, ignoreProperties, mode }, primary) => pipe([Policy.of(primary === true ? DOCUMENT : primary), Policy.of(isolated)] as const, ([document, shadow]) => ({ document, shadow: MODES[mode](document, shadow), queryUnits: shadow.units, ignoreProperties })),
    check: ({ sheet, options }) => [
        ...sheet.declarations.filter((decl) => !options.ignoreProperties(decl.prop)).flatMap((decl) => hits(decl, (sheet.shadow ? options.shadow : options.document).unitsOf(decl.prop)).map(({ unit, span }) => ({ node: decl, message: 'rejectedDecl' as const, args: [unit, decl.prop] as const, span }))),
        ...(sheet.shadow ? sheet.atRules.filter((atRule) => QUERY_AT_RULES.has(atRule.name.toLowerCase())) : []).flatMap((atRule) => hits(atRule, options.queryUnits).map(({ unit, span }) => ({ node: atRule, message: 'rejectedQuery' as const, args: [unit, atRule.name] as const, span }))),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { shadowDomUnits };
