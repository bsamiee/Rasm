import { assert, it } from '@effect/vitest';
import { degradeContent } from '@rasm/chat/degrade-content';
import { Effect } from 'effect';
import { Chat, type ChatError, ChatTest, type ChatUi } from 'effect/chat';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = ['Red', 'Blue'].map((label) => ({ label, value: label }));
const actions = [{ _tag: 'Select', id: 'color', placeholder: 'Color', options } as const, { _tag: 'LinkButton', label: 'Guide', url: 'https://guide.example' } as const, { _tag: 'Button', id: 'save', label: 'Save' } as const] satisfies readonly ChatUi.Action[];
const files = [{ name: 'report.txt', contentType: 'text/plain', content: new Uint8Array([65, 66]) }];
const replyTo = { messageId: 'old' };

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each<{
    readonly label: string;
    readonly capabilities: readonly ChatError.Capability[];
    readonly slots?: number;
    readonly text?: string;
    readonly requestedActions?: readonly ChatUi.Action[];
    readonly placedActions: readonly ChatUi.Action[];
    readonly degraded: readonly ChatError.Capability[];
    readonly markdown: string;
}>([
    { label: 'everything where each part is supported', capabilities: ['buttons', 'selects', 'replyTo', 'files'], slots: 3, placedActions: actions, degraded: [], markdown: 'Summary' },
    { label: 'the first button that fits', capabilities: ['buttons'], slots: 1, placedActions: actions.slice(1, 2), degraded: ['replyTo', 'files', 'selects', 'buttons'], markdown: 'Summary\n\nAttachments unavailable on test: report.txt\n- Color: Red, Blue\n- Save' },
    { label: 'text alone', capabilities: [], placedActions: [], degraded: ['replyTo', 'files', 'selects', 'buttons'], markdown: 'Summary\n\nAttachments unavailable on test: report.txt\n- Color: Red, Blue\n- [Guide](https://guide.example)\n- Save' },
    { label: 'a menu without a placeholder under no text', capabilities: [], text: '', requestedActions: [{ _tag: 'Select', id: 'color', options }], placedActions: [], degraded: ['replyTo', 'files', 'selects'], markdown: 'Attachments unavailable on test: report.txt\n- Options: Red, Blue' },
])(
    'keeps $label and writes out what a platform cannot show',
    Effect.fnUntraced(function* ({ capabilities, slots, text = 'Summary', requestedActions = actions, placedActions, degraded, markdown }) {
        const descriptor = yield* Chat.Chat.use((chat) => chat.descriptor('test')).pipe(Effect.provide(ChatTest.layer({ capabilities, limits: slots === undefined ? {} : { actionsPerMessage: slots } })));
        const whole = degraded.length === 0;
        const { content, degraded: degradedCapabilities } = degradeContent(descriptor, { markdown: text, replyTo, files, actions: requestedActions });
        assert.deepStrictEqual(content, { markdown, replyTo: whole ? replyTo : undefined, files: whole ? files : [], actions: [...placedActions] });
        assert.deepStrictEqual<readonly ChatError.Capability[]>(degradedCapabilities, degraded);
    }),
);
