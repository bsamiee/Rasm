import { Array, Equivalence, Function, Option, Predicate, Record, Result, Schema, SchemaIssue, Struct } from 'effect';
import { type Renderer, Validation } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';

// --- [TYPES] ---------------------------------------------------------------------------

interface IssueLine {
    readonly path: readonly PropertyKey[];
    readonly message: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const standardFormatter = SchemaIssue.makeFormatterStandardSchemaV1();
const defaultFormatter = SchemaIssue.makeFormatterDefault();

// --- [OPERATIONS] ----------------------------------------------------------------------

const lines = (issue: SchemaIssue.Issue): readonly IssueLine[] => Array.dedupe(standardFormatter(issue).issues.map(({ path = [], message }) => ({ path: path.map((segment): PropertyKey => (Predicate.hasProperty(segment, 'key') ? segment.key : segment)), message })));

const fieldErrors = (issue: SchemaIssue.Issue, formatPath: (path: readonly PropertyKey[]) => string = (path) => path.map(String).join('.')): Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>> =>
    Record.map(
        Array.groupBy(lines(issue), ({ path }) => formatPath(path)),
        Array.map(Struct.get('message')),
    );

const rule = <A, I>(schema: Schema.Codec<A, I>, message?: Validation.RuleMessage<I>): Validation.Rule<I> => Validation.Rule.fromSchema(schema, message ?? Function.flow(Schema.decodeResult(schema), Result.match({ onSuccess: () => '', onFailure: ({ issue }) => defaultFormatter(issue) })));

const firstInvalid = (refs: Record.ReadonlyRecord<string, Renderer.Ref<HTMLElement>>, errors: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>>): Option.Option<Renderer.Ref<HTMLElement>> => Record.findFirst(refs, (_, key) => Record.has(errors, key)).pipe(Option.map(([, ref]) => ref));

const summary = <Msg>(
    h: Html.H<Msg>,
    {
        issue,
        heading,
        formatLine = ({ path, message }) => (Array.isReadonlyArrayNonEmpty(path) ? `${path.map(String).join(' › ')} · ${message}` : message),
        onSelect,
    }: { readonly issue: Option.Option<SchemaIssue.Issue>; readonly heading?: string | undefined; readonly formatLine?: ((line: IssueLine) => string) | undefined; readonly onSelect?: ((path: readonly PropertyKey[]) => Msg) | undefined },
) =>
    issue.pipe(
        Option.map((current) =>
            Array.dedupeWith(
                lines(current).map((line) => ({ path: line.path, text: formatLine(line) })),
                Equivalence.mapInput(Equivalence.String, Struct.get('text')),
            ),
        ),
        Option.filter((entries) => Array.isReadonlyArrayNonEmpty(entries)),
        Option.map((entries) =>
            h.div.attrs({ 'data-form-summary': '', role: 'alert' }).children(
                heading === undefined ? undefined : h.p.attr('data-form-summary-heading', '').children(heading),
                h.ul.attr('data-form-summary-list', '').children(
                    entries.map(({ path, text }) =>
                        h.li.key(text).children(
                            onSelect === undefined
                                ? text
                                : Button(h, { onPress: onSelect(path) })
                                      .attr('data-form-summary-action', '')
                                      .children(text),
                        ),
                    ),
                ),
            ),
        ),
        Option.getOrUndefined,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Form = { lines, fieldErrors, rule, firstInvalid, summary } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Form };
