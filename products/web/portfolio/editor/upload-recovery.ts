import { ConfirmDialog } from '@rasm/web-ui/interaction/confirm-dialog';
import { Array, Result } from 'effect';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { RequestAlert } from '#/editor/request-alert';
import type { EditorState } from '#/editor/state';
import { Labels } from '#/media/labels';
import type { Recovery } from '#/model/api';

// --- [CONSTANTS] -----------------------------------------------------------------------

const actions = {
    incomplete: { label: 'Discard incomplete upload', description: 'Deletes partial upload data. Add original file again to upload it' },
    cleanup: { label: 'Remove leftover upload data', description: 'Uploaded file and its placements stay' },
    removing: { label: 'Finish removal', description: 'Deletes remaining upload data of removed file' },
} as const satisfies Record<Recovery['status'], { readonly label: string; readonly description: string }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderRecoveryList = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly status: 'loading' | 'failed' | 'ready';
        readonly uploads: readonly Recovery[];
        readonly error: typeof EditorState.RequestError.Type | null;
        readonly discarding: boolean;
        readonly queuedAssetIds: ReadonlySet<string>;
        readonly onDiscard: (upload: Recovery) => Msg;
    },
) => {
    const { status, uploads, error, discarding, queuedAssetIds, onDiscard } = options;
    if (status === 'loading') {
        return h.output.class('hint').children('Checking incomplete uploads…');
    }
    if (status === 'failed' && error !== null) {
        return RequestAlert(h, { error });
    }
    if (uploads.length === 0) {
        return h.p.class('hint').children('No incomplete uploads');
    }
    return [
        h.p.class('hint').children('Interrupted uploads stay private. Discard uploads missing from queue and add their files again'),
        h.ul(
            uploads.map((upload) => {
                const active = queuedAssetIds.has(upload.id);
                const action = actions[upload.status];
                return h.li.key(upload.id).children(
                    h.span(upload.name),
                    ConfirmDialog(h, {
                        key: `discard-${upload.id}`,
                        props: {
                            ...Labels.confirmation,
                            description: Labels.joinDetails([upload.name, action.description]),
                            triggerLabel: action.label,
                            title: action.label,
                            confirmLabel: action.label,
                            disabled: discarding || active,
                        },
                        onEmit: { Confirmed: () => onDiscard(upload) },
                    }),
                    active ? h.p.class('hint').children('Retry or remove file in upload queue first') : undefined,
                );
            }),
        ),
    ];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const UploadRecovery = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly status: 'loading' | 'failed' | 'ready';
        readonly uploads: readonly Recovery[];
        readonly error: typeof EditorState.RequestError.Type | null;
        readonly discarding: boolean;
        readonly discardError: { readonly upload: Recovery; readonly error: typeof EditorState.RequestError.Type } | null;
        readonly queued: readonly (typeof EditorState.UploadItem.Type)[];
        readonly onRefresh: Msg;
        readonly onDiscard: (upload: Recovery) => Msg;
    },
) => {
    const { status, uploads, error, discarding, discardError, queued, onRefresh, onDiscard } = options;
    const queuedAssetIds = new Set(Array.filterMap(queued, (item) => (item.assetId !== null && item.status !== 'done' ? Result.succeed(item.assetId) : Result.failVoid)));
    return h.section.class('upload-recovery').children(
        h.header(
            h.h3('Upload recovery'),
            Button(h, { props: { disabled: status === 'loading' || discarding }, onPress: onRefresh })
                .class('button', 'button-ghost')
                .children('Refresh'),
        ),
        discarding ? h.output.class('hint').children('Removing upload data…') : undefined,
        discardError === null ? undefined : h.div(h.p.class('file-name', 'hint').children(discardError.upload.name), RequestAlert(h, { error: discardError.error })),
        renderRecoveryList(h, { status, uploads, error, discarding, queuedAssetIds, onDiscard }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { UploadRecovery };
