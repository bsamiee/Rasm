import { translate } from '@rasm/format/translate';
import { Array, Equal, Function, Option, Predicate, Schema, SchemaIssue, Struct } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { FormField } from '#/form/field';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const Root = Html.ref('ErrorSummary', 'div');

// --- [TYPES] ---------------------------------------------------------------------------

const ErrorSummaryMessage = UiSchema.TaggedEnum({ Shown: {}, Selected: { path: FormField.Path } });

const ErrorSummaryEvents = UiSchema.TaggedEnum({ Selected: { path: FormField.Path } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    { problem: 'There is a problem', issue: ({ path, message }: { readonly path: string; readonly message: string }) => `${path} · ${message}`, pathSeparator: ' › ' },
    { ar: { problem: 'توجد مشكلة', issue: ({ path, message }) => `${path}: ${message}`, pathSeparator: ' › ' }, fa: { problem: 'مشکلی پیش آمده است', issue: ({ path, message }) => `${path}: ${message}`, pathSeparator: ' › ' } },
);

const formatter = SchemaIssue.makeFormatterStandardSchemaV1();

const lines = Function.memoize((issue: SchemaIssue.Issue): readonly { readonly path: readonly PropertyKey[]; readonly message: string }[] =>
    Array.dedupe(formatter(issue).issues.map(({ path = [], message }) => ({ path: path.map((segment) => (Predicate.hasProperty(segment, 'key') ? segment.key : segment)), message }))),
);

const ErrorSummary = Object.assign(
    Html.component({
        name: 'ErrorSummary',
        props: Schema.Struct({ issue: Schema.Option(Schema.declare(SchemaIssue.isIssue, { expected: 'SchemaIssue' })), heading: Schema.optional(Schema.String) }),
        model: Schema.Null,
        message: ErrorSummaryMessage,
        events: ErrorSummaryEvents,
        reads: { locale: { provider: LocaleProvider, optional: true } },
    }).make({
        init: ($) => Option.match($.props.issue, { onNone: () => null, onSome: () => $.set(null).run(HtmlCommand.focus(Root, () => Component.noop)) }),
        update: { Shown: ($) => $.run(HtmlCommand.focus(Root, () => Component.noop)), Selected: ($, { path }) => $.emit(ErrorSummaryEvents.Selected({ path })) },
        onPropsChange: (props, previous) => (Option.isSome(props.issue) && !Equal.equals(props.issue, previous.issue) ? ErrorSummaryMessage.Shown() : undefined),
        view: (h) => {
            const messages = texts(h.reads.locale);
            return h.div
                .ref(Root)
                .attrs({ 'data-error-summary': '', role: 'alert', tabindex: '-1', hidden: Option.match(h.props.issue, { onNone: () => '', onSome: () => undefined }) })
                .children(
                    Option.map(h.props.issue, (issue) => [
                        h.h2.attr('data-error-summary-heading', '').children(h.props.heading ?? messages.problem),
                        h.ul.attr('data-error-summary-list', '').children(
                            lines(issue).map(({ path, message }, index) => {
                                const segments = path.map((segment) => globalThis.String(segment));
                                const text = Array.isReadonlyArrayNonEmpty(segments) ? messages.issue({ path: segments.join(messages.pathSeparator), message }) : message;
                                return h.li.key(`${segments.join('.')}:${index}`).children(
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
    {
        lines,
        at: (issue: SchemaIssue.Issue, path: readonly PropertyKey[]): readonly string[] =>
            lines(issue)
                .filter((line) => Equal.equals(line.path, path))
                .map(Struct.get('message')),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ErrorSummary };
