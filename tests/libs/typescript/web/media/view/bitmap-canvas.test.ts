import { it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Effect } from 'effect';
import { HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story, TestHost } from 'effect/ui/testing';
import { expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const props = { source: new Blob(['preview']), subject: 'thumb', alt: Alt.cases.Described.make({ text: 'Preview' }) };
const decorative = Alt.cases.Decorative.make({});

// --- [COMPOSITION] ---------------------------------------------------------------------

it('announces a described canvas as a named image and hides a decorative one', () => {
    const hidden = HtmlScene.start(BitmapCanvas, { ...props, alt: decorative }).current.get(Locator.tag('canvas')).attrs;

    expect(HtmlScene.start(BitmapCanvas, props).current.all(HtmlLocator.role('img', { name: 'Preview' }))).toHaveLength(1);
    expect([hidden?.['aria-hidden'], hidden?.['role'], hidden?.['aria-label']]).toStrictEqual(['true', undefined, undefined]);
});

it.each([
    { change: 'alternative text', patch: { alt: decorative }, status: 'loaded' },
    { change: 'source', patch: { source: new ArrayBuffer(4) }, status: 'pending' },
    { change: 'subject', patch: { subject: 'other' }, status: 'pending' },
])('is $status after a loaded canvas changes its $change', ({ patch, status }) => {
    const story = Story.start(BitmapCanvas, props).send({ _tag: 'Loaded' });
    story.props({ ...props, ...patch });

    expect(story.current.model.status).toBe(status);
});

it.live(
    'server-renders into a valid HTML document',
    Effect.fnUntraced(function* () {
        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Canvas</title></head><body><!--app-html--></body></html>', yield* HtmlServer.renderToHtml(BitmapCanvas, props)));
    }, Effect.provide(TestHost.layer())),
);
