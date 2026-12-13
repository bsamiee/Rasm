import { Effect, Function, Option, type Predicate, Record, Schema, Struct } from 'effect';
import type { AtRule, Declaration } from 'postcss';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Policy = readonly { readonly matches: Predicate.Predicate<string>; readonly units: ReadonlySet<string> }[];

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOCUMENT = { '/^(font|font-size|line-height)$/i': ['px'] } as const;
const ISOLATED = { '/.*/': ['rem', 'rlh'] } as const;
const QUERY_AT_RULES = new Set(['media', 'container']);
const MODES = {
    replace: ({ isolated }: { readonly document: Policy; readonly isolated: Policy }): Policy => isolated,
    merge: ({ document, isolated }: { readonly document: Policy; readonly isolated: Policy }): Policy => [...document, ...isolated],
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodePattern = Schema.decodeUnknownOption(LintRule.Pattern);
const Table = Schema.Record(Schema.String, Schema.Array(Schema.String)).check(Schema.makeFilter((table) => Record.keys(table).every((key) => Option.isSome(decodePattern(key))), { expected: 'literal strings or valid /pattern/flags regular expressions as keys' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const policy = (table: Record.ReadonlyRecord<string, readonly string[]>): Policy =>
    Record.toEntries(table).map(([pattern, units]) => ({ matches: Option.getOrElse(decodePattern(pattern), () => Function.constFalse), units: new Set(units.map((unit) => unit.toLowerCase())) }));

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
        isolated: Table.pipe(Schema.withDecodingDefaultKey(Effect.succeed(ISOLATED))),
        ignoreProperties: LintRule.Patterns,
        mode: Schema.Literals(Struct.keys(MODES)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('replace' as const))),
    },
    compile: ({ isolated, ignoreProperties, mode }, primary) => {
        const policies = { document: policy(primary === true ? DOCUMENT : primary), isolated: policy(isolated) };
        return { document: policies.document, shadow: MODES[mode](policies), queryUnits: new Set(policies.isolated.flatMap(({ units }) => [...units])), ignoreProperties };
    },
    check: ({ sheet, options }) => {
        const scoped = sheet.shadow ? options.shadow : options.document;
        return [
            ...sheet.declarations
                .filter((decl) => !options.ignoreProperties(decl.prop))
                .flatMap((decl) =>
                    hits(decl, new Set(scoped.filter(({ matches }) => matches(decl.prop)).flatMap(({ units }) => [...units]))).map(({ unit, span }) => ({ node: decl, message: 'rejectedDecl' as const, args: [unit, decl.prop] as const, span })),
                ),
            ...(sheet.shadow ? sheet.atRules.filter((atRule) => QUERY_AT_RULES.has(atRule.name.toLowerCase())) : []).flatMap((atRule) =>
                hits(atRule, options.queryUnits).map(({ unit, span }) => ({ node: atRule, message: 'rejectedQuery' as const, args: [unit, atRule.name] as const, span })),
            ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { shadowDomUnits };
