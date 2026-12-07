import { Array, Equivalence, Option, Predicate, Record, Result, Schema, SchemaIssue, Struct } from 'effect';
import { type Renderer, Validation } from 'effect/ui';
import { type Html, HtmlCommand } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

interface IssueLine {
    readonly path: readonly PropertyKey[];
    readonly message: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const standardFormatter = SchemaIssue.makeFormatterStandardSchemaV1();
const defaultFormatter = SchemaIssue.makeFormatterDefault();

// --- [OPERATIONS] ----------------------------------------------------------------------

const lines = (issue: SchemaIssue.Issue): readonly IssueLine[] => standardFormatter(issue).issues.map(({ path = [], message }) => ({ path: path.map((segment): PropertyKey => (Predicate.hasProperty(segment, 'key') ? segment.key : segment)), message }));

const fieldErrors = (issue: SchemaIssue.Issue, formatPath: (path: readonly PropertyKey[]) => string = (path) => path.map(String).join('.')): Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>> =>
    Record.map(
        Array.groupBy(lines(issue), ({ path }) => formatPath(path)),
        Array.map(Struct.get('message')),
    );

const rule = <A, I>(schema: Schema.Codec<A, I>, message?: Validation.RuleMessage<I>): Validation.Rule<I> => {
    const decode = Schema.decodeResult(schema);
    return Validation.Rule.fromSchema(schema, message ?? ((value) => Result.match(decode(value), { onSuccess: () => '', onFailure: ({ issue }) => defaultFormatter(issue) })));
};

const focusFirstInvalid = <K extends string, Msg>(order: readonly K[], errors: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>>, refs: Record.ReadonlyRecord<K, Renderer.Ref<HTMLElement>>, onResult: (result: HtmlCommand.Found) => Msg, options?: Html.FocusOptions) =>
    Array.findFirst(order, (key) => Record.has(errors, key)).pipe(Option.map((key) => HtmlCommand.focus(refs[key], onResult, options)));

const summary = <Msg>(h: Html.H<Msg>, { issue, heading, formatLine, onSelect }: { readonly issue: Option.Option<SchemaIssue.Issue>; readonly heading?: string | undefined; readonly formatLine?: ((line: IssueLine) => string) | undefined; readonly onSelect?: ((path: readonly PropertyKey[]) => Msg) | undefined }) =>
    issue.pipe(
        Option.map((current) =>
            Array.dedupeWith(
                lines(current).map((line) => ({ path: line.path, text: formatLine?.(line) ?? (Array.isReadonlyArrayNonEmpty(line.path) ? `${line.path.map(String).join(' › ')} · ${line.message}` : line.message) })),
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
                                : h.button
                                      .attrs({ 'data-form-summary-action': '', type: 'button' })
                                      .on('click', () => onSelect(path))
                                      .children(text),
                        ),
                    ),
                ),
            ),
        ),
        Option.getOrUndefined,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Form = { lines, fieldErrors, rule, focusFirstInvalid, summary } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Form };
