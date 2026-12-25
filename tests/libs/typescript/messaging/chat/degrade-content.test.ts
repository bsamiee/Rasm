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

it.effect.each<{ readonly label: string; readonly capabilities: readonly ChatError.Capability[]; readonly slots?: number; readonly kept: readonly ChatUi.Action[]; readonly degraded: readonly ChatError.Capability[]; readonly markdown: string }>([
    { label: 'everything where each part is supported', capabilities: ['buttons', 'selects', 'replyTo', 'files'], slots: 3, kept: actions, degraded: [], markdown: 'Summary' },
    { label: 'the first button that fits', capabilities: ['buttons'], slots: 1, kept: actions.slice(1, 2), degraded: ['replyTo', 'files', 'selects', 'buttons'], markdown: 'Summary\n\nAttachments unavailable on test: report.txt\n- Color: Red, Blue\n- Save' },
    { label: 'text alone', capabilities: [], kept: [], degraded: ['replyTo', 'files', 'selects', 'buttons'], markdown: 'Summary\n\nAttachments unavailable on test: report.txt\n- Color: Red, Blue\n- [Guide](https://guide.example)\n- Save' },
])(
    'keeps $label and writes out what a platform cannot show',
    Effect.fnUntraced(function* ({ capabilities, slots, kept, degraded, markdown }) {
        const descriptor = yield* Chat.Chat.use((chat) => chat.descriptor('test')).pipe(Effect.provide(ChatTest.layer({ capabilities, limits: slots === undefined ? {} : { actionsPerMessage: slots } })));
        const whole = degraded.length === 0;
        const { content, degraded: lost } = degradeContent(descriptor, { markdown: 'Summary', replyTo, files, actions });
        assert.deepStrictEqual(content, { markdown, replyTo: whole ? replyTo : undefined, files: whole ? files : [], actions: [...kept] });
        assert.deepStrictEqual<readonly ChatError.Capability[]>(lost, degraded);
    }),
);
