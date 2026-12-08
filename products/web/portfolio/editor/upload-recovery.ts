import { ConfirmDialog } from '@rasm/web-ui/interaction/confirm-dialog';
import { Array } from 'effect';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { RequestAlert } from '#/editor/request-alert';
import { EditorState } from '#/editor/state';
import { Labels } from '#/media/labels';
import type { Api } from '#/model/api';

// --- [CONSTANTS] -----------------------------------------------------------------------

const actions = {
    incomplete: { label: 'Discard incomplete upload', description: 'Deletes partial upload data. Add original file again to upload it' },
    cleanup: { label: 'Remove leftover upload data', description: 'Uploaded file and its placements stay' },
    removing: { label: 'Finish removal', description: 'Deletes remaining upload data of removed file' },
} as const satisfies Record<(typeof Api.Recovery.Type)['status'], { readonly label: string; readonly description: string }>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const UploadRecovery = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly recovery: typeof EditorState.RecoveryLoad.Type;
        readonly discarding: boolean;
        readonly discardError: typeof EditorState.DiscardUploadOutcome.cases.Failed.Type | null;
        readonly queued: readonly (typeof EditorState.UploadItem.Type)[];
        readonly onRefresh: Msg;
        readonly onDiscard: (upload: typeof Api.Recovery.Type) => Msg;
    },
) => {
    const { recovery, discarding, discardError, queued, onRefresh, onDiscard } = options;
    const queuedAssetIds = new Set(Array.getSomes(queued.map((item) => EditorState.pendingAsset(item.status))));
    return h.section.class('upload-recovery').children(
        h.header(
            h.h3('Upload recovery'),
            Button(h, { props: { disabled: EditorState.RecoveryLoad.guards.Loading(recovery) || discarding }, onPress: onRefresh })
                .class('button', 'button-ghost')
                .children('Refresh'),
        ),
        discarding ? h.output.class('hint').children('Removing upload data…') : undefined,
        discardError === null ? undefined : h.div(h.p.class('file-name', 'hint').children(discardError.upload.name), RequestAlert(h, { error: discardError.error })),
        EditorState.RecoveryLoad.match(recovery, {
            Loading: () => h.output.class('hint').children('Checking incomplete uploads…'),
            Failed: ({ error }) => RequestAlert(h, { error }),
            Loaded: ({ uploads }) =>
                Array.isReadonlyArrayEmpty(uploads)
                    ? h.p.class('hint').children('No incomplete uploads')
                    : [
                          h.p.class('hint').children('Interrupted uploads stay private. Discard uploads missing from queue and add their files again'),
                          h.ul(
                              uploads.map((upload) => {
                                  const active = queuedAssetIds.has(upload.id);
                                  const { label, description } = actions[upload.status];
                                  return h.li.key(upload.id).children(
                                      h.span(upload.name),
                                      ConfirmDialog(h, {
                                          key: `discard-${upload.id}`,
                                          props: {
                                              ...Labels.confirmation,
                                              description: Labels.joinDetails([upload.name, description]),
                                              triggerLabel: label,
                                              title: label,
                                              confirmLabel: label,
                                              disabled: discarding || active,
                                          },
                                          onEmit: { Confirmed: () => onDiscard(upload) },
                                      }),
                                      active ? h.p.class('hint').children('Retry or remove file in upload queue first') : undefined,
                                  );
                              }),
                          ),
                      ],
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { UploadRecovery };
