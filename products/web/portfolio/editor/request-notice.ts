import { InputErrorSummary } from '@rasm/web-ui/input/error-summary';
import { Match, Option } from 'effect';
import type { Html } from 'effect/ui/html';
import { EditorState } from '#/editor/state';

// --- [OPERATIONS] ----------------------------------------------------------------------

const RequestNotice = <Msg>(h: Html.H<Msg>, options: { readonly error: typeof EditorState.RequestError.Type; readonly conflict?: string | undefined; readonly onField?: ((path: readonly PropertyKey[]) => Msg) | undefined }) => {
    const { error, conflict, onField } = options;
    return EditorState.RequestError.guards.SchemaError(error)
        ? InputErrorSummary(h, { props: { issue: Option.some(error.issue) }, onEmit: { Selected: ({ path }) => onField?.(path) } })
        : h.div
              .class('request-notice', 'caption')
              .attrs({ 'data-surface': 'panel', role: 'alert' })
              .children(
                  Match.valueTags(error, {
                      PreconditionFailed: ({ revision }) => h.p(`Draft revision ${revision} saved in another tab. Edits stay here until reload replaces them or replacing keeps them`),
                      UploadRefused: () => h.p('Action conflicts with current state'),
                      Unauthorized: () => h.p('Sign in as owner to edit'),
                      Forbidden: () => h.p('Sign in as owner to edit'),
                      NotFound: () => h.p('Upload data already removed. Refresh list'),
                      Conflict: () => h.p(conflict ?? 'Action conflicts with current state'),
                      ServiceUnavailable: () => h.p('Service unavailable. Edits stay here'),
                      HttpClientError: () => h.p('Request failed. Edits stay here. Retry'),
                  }),
              );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { RequestNotice };
