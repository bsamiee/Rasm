import { Array, Equal, Option, Predicate, Schema, SchemaIssue, Struct } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { Field } from '#/form/field';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const formatter = SchemaIssue.makeFormatterStandardSchemaV1();

const undetermined = new Intl.Locale('und');

const Root = Html.ref('ErrorSummary', 'div');

// --- [MODELS] --------------------------------------------------------------------------

const ErrorSummaryMessage = UiSchema.TaggedEnum({ Shown: {}, Selected: { path: Field.Path } });

const ErrorSummaryEvents = UiSchema.TaggedEnum({ Selected: { path: Field.Path } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const lines = (issue: SchemaIssue.Issue): readonly { readonly path: readonly PropertyKey[]; readonly message: string }[] => Array.dedupe(formatter(issue).issues.map(({ path = [], message }) => ({ path: path.map((segment) => (Predicate.hasProperty(segment, 'key') ? segment.key : segment)), message })));

const at = (issue: SchemaIssue.Issue, path: readonly PropertyKey[]): readonly string[] =>
    lines(issue)
        .filter((line) => Equal.equals(line.path, path))
        .map(Struct.get('message'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const ErrorSummary = Object.assign(
    Html.component({
        name: 'ErrorSummary',
        props: Schema.Struct({ issue: Schema.Option(Schema.declare(SchemaIssue.isIssue, { expected: 'SchemaIssue' })), heading: Schema.optional(Schema.String) }),
        model: Schema.Null,
        message: ErrorSummaryMessage,
        events: ErrorSummaryEvents,
        reads: { locale: { provider: Messages.Locale, optional: true } },
    }).make({
        init: ($) => (Option.isSome($.props.issue) ? $.set(null).run(HtmlCommand.focus(Root, () => Component.noop)) : null),
        update: {
            Shown: ($) => $.run(HtmlCommand.focus(Root, () => Component.noop)),
            Selected: ($, { path }) => $.emit(ErrorSummaryEvents.Selected({ path })),
        },
        onPropsChange: ({ issue }) => (Option.isSome(issue) ? ErrorSummaryMessage.Shown() : undefined),
        view: (h) => {
            const messages = Messages.builtin(h.reads.locale ?? undetermined);
            return h.div
                .ref(Root)
                .attrs({ 'data-error-summary': '', role: 'alert', tabindex: '-1', hidden: Option.isNone(h.props.issue) ? '' : undefined })
                .children(
                    Option.map(h.props.issue, (issue) => [
                        h.h2.attr('data-error-summary-heading', '').children(h.props.heading ?? messages.problem),
                        h.ul.attr('data-error-summary-list', '').children(
                            lines(issue).map(({ path, message }) => {
                                const text = Array.isReadonlyArrayNonEmpty(path) ? messages.issue({ path: path.map((segment) => globalThis.String(segment)).join(messages.pathSeparator), message }) : message;
                                return h.li.key(text).children(
                                    Button(h, { onPress: ErrorSummaryMessage.Selected({ path }) })
                                        .attr('data-error-summary-action', '')
                                        .children(text),
                                );
                            }),
                        ),
                    ]).pipe(Option.getOrUndefined),
                );
        },
    }),
    { lines, at },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ErrorSummary };
