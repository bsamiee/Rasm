import { assert, it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Effect } from 'effect';
import { TestConsole } from 'effect/testing';
import { HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story, TestHost } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const { buffer } = Uint8Array.of(3, 8, 2);
const props = { source: new Blob(['preview']), subject: 'thumb', alt: Alt.cases.Described.make({ text: 'Preview' }) };
const decorative = Alt.cases.Decorative.make({});
const canvas = Locator.tag('canvas');

// --- [TESTS] ---------------------------------------------------------------------------

it('announces a described canvas as a named image and hides a decorative one', () => {
    const hidden = HtmlScene.start(BitmapCanvas, { ...props, alt: decorative }).current.get(canvas).attrs;
    assert.lengthOf(HtmlScene.start(BitmapCanvas, props).current.all(HtmlLocator.role('img', { name: props.alt.text })), 1);
    assert.deepStrictEqual([hidden?.['aria-hidden'], hidden?.['role'], hidden?.['aria-label']], ['true', undefined, undefined]);
});

it.each([
    { change: 'alternative text', patch: { alt: decorative }, status: 'loaded' },
    { change: 'blob contents at the same size', patch: { source: new Blob(['drawing']) }, status: 'loading' },
    { change: 'buffer reference with identical bytes', source: buffer, patch: { source: buffer.slice(0) }, status: 'loading' },
    { change: 'subject', patch: { subject: 'other' }, status: 'loading' },
])('renders $status after a change to $change', ({ source = props.source, patch, status }) => {
    const original = { ...props, source: source.slice(0) };
    const loaded = Story.start(BitmapCanvas, original).send({ _tag: 'Loaded' });
    assert.strictEqual(loaded.model.status, 'loaded');
    const next = { ...original, ...patch };
    HtmlScene.start(BitmapCanvas, next).given(loaded.props(next).model).expect(canvas).toHaveAttribute('data-status', status);
});

it.live(
    'server-renders into a valid HTML document, and says nothing in the log of the server',
    Effect.fnUntraced(
        function* () {
            yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Canvas</title></head><body><!--app-html--></body></html>', yield* HtmlServer.renderToHtml(BitmapCanvas, props)));
            assert.deepStrictEqual(yield* TestConsole.logLines, []);
        },
        Effect.provide([TestHost.layer(), TestConsole.layer]),
    ),
);
