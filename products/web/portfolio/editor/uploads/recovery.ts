import type { OverlayConfirm } from '@rasm/web-ui/overlay/host';
import { Array } from 'effect';
import type { Command } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { RequestAlert } from '#/editor/request-alert';
import { EditorState } from '#/editor/state';
import type { Api } from '#/model/api';
import { Labels } from '#/model/labels';

// --- [VALUES] --------------------------------------------------------------------------

const discardTexts = {
    incomplete: { label: 'Discard incomplete upload', description: 'Deletes partial upload data. Add original file again to upload it' },
    leftover: { label: 'Remove leftover upload data', description: 'Uploaded file and its placements stay' },
    removing: { label: 'Finish removal', description: 'Deletes remaining upload data of removed file' },
} as const satisfies Record<(typeof Api.IncompleteUpload.Type)['status'], { readonly label: string; readonly description: string }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const UploadRecovery = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly recovery: typeof EditorState.RecoveryLoad.Type;
        readonly discarding: boolean;
        readonly discardError: typeof EditorState.DiscardUploadOutcome.cases.Failed.Type | null;
        readonly queued: readonly (typeof EditorState.UploadItem.Type)[];
        readonly onRefresh: Msg;
        readonly onDiscard: (prompt: Command.ArgsOf<typeof OverlayConfirm.args>, upload: typeof Api.IncompleteUpload.Type) => Msg;
    },
) => {
    const { recovery, discarding, discardError, queued, onRefresh, onDiscard } = options;
    const queuedAssetIds = new Set(Array.getSomes(Array.map(queued, (item) => EditorState.pendingAsset(item.status))));
    return h.section
        .class('upload-recovery')
        .attr('data-stack', 'xs')
        .children(
            h.header.attr('data-row', 'between').children(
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
                                      const isQueued = queuedAssetIds.has(upload.id);
                                      const { label, description } = discardTexts[upload.status];
                                      const confirmation = Labels.confirm(label, Labels.joinDetails([upload.name, description]));
                                      return h.li
                                          .key(upload.id)
                                          .attr('data-row', 'between')
                                          .children(
                                              h.span.class('caption').children(upload.name),
                                              Button(h, { props: { disabled: discarding || isQueued }, onPress: onDiscard(confirmation, upload) })
                                                  .class('button', 'button-ghost')
                                                  .children(confirmation.title),
                                              isQueued ? h.p.class('hint').children('Retry or remove file in upload queue first') : undefined,
                                          );
                                  }),
                              ),
                          ],
            }),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { UploadRecovery };
