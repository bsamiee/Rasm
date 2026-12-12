import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { Match, Option } from 'effect';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { EditorState } from '#/editor/state';

// --- [COMPOSITION] ---------------------------------------------------------------------

const RequestAlert = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly error: typeof EditorState.RequestError.Type;
        readonly conflict?: string | undefined;
        readonly onField?: ((path: readonly PropertyKey[]) => Msg) | undefined;
    },
) => {
    const { error, conflict, onField } = options;
    return EditorState.RequestError.guards.SchemaError(error)
        ? ErrorSummary(h, { props: { issue: Option.some(error.issue) }, onEmit: { Selected: ({ path }) => onField?.(path) } })
        : h.div
              .class('request-alert', 'caption')
              .attrs({ 'data-surface': 'panel', role: 'alert' })
              .children(
                  Match.valueTags(error, {
                      PlacementConflictError: ({ placements }) => [
                          h.p('Draft places files missing from library or of another type. Remove each placement or upload its file again'),
                          h.ul(
                              placements.map(({ path, assetId }) =>
                                  h.li.key(path.join('.')).children(
                                      onField === undefined
                                          ? assetId
                                          : Button(h, { onPress: onField(path) })
                                                .class('alert-link')
                                                .children(path.join(' › ')),
                                  ),
                              ),
                          ),
                      ],
                      PreconditionFailedError: ({ revision }) => h.p(`Draft revision ${revision} saved in another tab. Edits stay here until reload replaces them or replacing keeps them`),
                      UploadRefusedError: ({ message }) => h.p(message),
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

export { RequestAlert };
