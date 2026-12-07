import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { EditorState } from '#/editor/state';

// --- [COMPOSITION] ---------------------------------------------------------------------

const RequestAlert = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly error: typeof EditorState.RequestError.Type;
        readonly conflict?: string | undefined;
        readonly onField?: ((path: readonly (string | number)[]) => Msg) | undefined;
    },
) => {
    const { error, conflict, onField } = options;
    return h.div
        .class('request-alert')
        .attr('role', 'alert')
        .children(
            EditorState.RequestError.match(error, {
                SchemaError: ({ lines }) => [
                    h.p('Invalid fields'),
                    h.ul(
                        lines.map(({ path, message }) => {
                            const text = path.length > 0 ? `${path.join(' › ')} · ${message}` : message;
                            return h.li.key(text).children(
                                onField === undefined
                                    ? text
                                    : Button(h, { onPress: onField(path) })
                                          .class('alert-link')
                                          .children(text),
                            );
                        }),
                    ),
                ],
                PlacementConflict: ({ placements }) => [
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
                PreconditionFailed: ({ revision }) => h.p(`Draft revision ${revision} saved in another tab. Edits stay here until reload replaces them or replacing keeps them`),
                UploadRefused: ({ message }) => h.p(message),
                Unauthorized: () => h.p('Sign in as owner to edit'),
                Forbidden: () => h.p('Sign in as owner to edit'),
                NotFound: () => h.p('Upload data already removed. Refresh list'),
                Conflict: () => h.p(conflict ?? 'Action conflicts with current state'),
                ServiceUnavailable: () => h.p('Service unavailable. Edits stay here'),
                HttpClientError: () => h.p('Request failed. Edits stay here. Try again'),
            }),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { RequestAlert };
