import { Array, Equivalence, Option, pipe, Record, Result, Schema, SchemaIssue, Struct } from 'effect';
import type { Renderer, Validation } from 'effect/ui';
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

const lines = (issue: SchemaIssue.Issue): readonly IssueLine[] =>
    standardFormatter(issue).issues.map(({ path = [], message }) => ({
        path: path.map((segment): PropertyKey => (typeof segment === 'object' ? segment.key : segment)),
        message,
    }));

const fieldErrors = (issue: SchemaIssue.Issue, formatPath: (path: readonly PropertyKey[]) => string = (path) => path.map(String).join('.')): Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>> =>
    Record.map(
        Array.groupBy(lines(issue), ({ path }) => formatPath(path)),
        Array.map(Struct.get('message')),
    );

const rule = <A, I>(schema: Schema.Codec<A, I>, message?: Validation.RuleMessage<I>): Validation.Rule<I> => {
    const decode = Schema.decodeResult(schema);
    return [
        (value) => Result.isSuccess(decode(value)),
        message ??
            ((value) =>
                Result.match(decode(value), {
                    onSuccess: () => '',
                    onFailure: ({ issue }) => defaultFormatter(issue),
                })),
    ];
};

const focusFirstInvalid = <K extends string, Msg>(order: readonly K[], errors: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>>, refs: Readonly<Record<K, Renderer.Ref<HTMLElement>>>, onResult: (result: HtmlCommand.Found) => Msg, options?: Html.FocusOptions) =>
    Array.findFirst(order, (key) => Record.has(errors, key)).pipe(Option.map((key) => HtmlCommand.focus(refs[key], onResult, options)));

const summary = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly issue: Option.Option<SchemaIssue.Issue>;
        readonly heading?: string | undefined;
        readonly className?: string | undefined;
        readonly listClassName?: string | undefined;
        readonly buttonClassName?: string | undefined;
        readonly formatLine?: ((line: IssueLine) => string) | undefined;
        readonly onSelect?: ((path: readonly PropertyKey[]) => Msg) | undefined;
    },
) =>
    Option.flatMap(options.issue, (issue) => {
        const entries = pipe(
            lines(issue),
            Array.map((line) => ({
                path: line.path,
                text: options.formatLine?.(line) ?? (Array.isReadonlyArrayNonEmpty(line.path) ? `${line.path.map(String).join(' › ')} · ${line.message}` : line.message),
            })),
            Array.dedupeWith(Equivalence.mapInput(Equivalence.String, Struct.get('text'))),
        );
        return Array.isReadonlyArrayNonEmpty(entries) ? Option.some(entries) : Option.none();
    }).pipe(
        Option.map((entries) =>
            h.div
                .class(options.className)
                .attr('role', 'alert')
                .children(
                    options.heading === undefined ? undefined : h.p(options.heading),
                    h.ul.class(options.listClassName).children(
                        entries.map(({ path, text }) =>
                            h.li.key(text).children(
                                options.onSelect === undefined
                                    ? text
                                    : h.button
                                          .class(options.buttonClassName)
                                          .attr('type', 'button')
                                          .on('click', () => options.onSelect?.(path))
                                          .children(text),
                            ),
                        ),
                    ),
                ),
        ),
        Option.getOrUndefined,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const SchemaValidation = { lines, fieldErrors, rule, focusFirstInvalid, summary } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { type IssueLine, SchemaValidation };
