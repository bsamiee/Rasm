import { assert, it } from '@effect/vitest';
import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Icon } from '@rasm/web-ui/display/icon';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Signs = Html.component({ name: 'Signs', props: Schema.Struct({ source: Schema.Literals(['sprite', 'lines', 'mask']) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.p.children(
            {
                sprite: () => Icon(h, SpriteSymbol.make({ id: 'sheet-mark', viewBox: [-2, 3, 40, 15] }), { label: 'Sheet mark' }),
                lines: () => Icon(h, [['path', { d: 'M 1 3 L 8 9', 'stroke-width': 3 }]], { directional: true }),
                mask: () => Icon(h, Icon.Mask.make({ url: String.raw`/icons/pin"2\left.svg` }), { label: 'Pinned' }),
            }[h.props.source](),
        ),
});

// --- [TESTS] ---------------------------------------------------------------------------

it('references a sprite in its own view box and announces its label', () => {
    const scene = HtmlScene.start(Signs, { source: 'sprite' });
    scene.expect(HtmlLocator.role('img', { name: 'Sheet mark' })).toHaveAttributes({ viewBox: '-2 3 40 15', 'aria-hidden': false });
    scene.expect(Locator.tag('use')).toHaveAttribute('href', '#sheet-mark');
});

it('marks unlabelled line art as directional and hides it from assistive technology', () => {
    const scene = HtmlScene.start(Signs, { source: 'lines' });
    scene.expect(Locator.tag('svg')).toHaveAttributes({ 'aria-hidden': 'true', 'data-directional': '' });
    scene.expect(Locator.tag('path')).toHaveAttributes({ d: 'M 1 3 L 8 9', 'stroke-width': '3' });
    scene.expect(HtmlLocator.role('img')).toBeAbsent();
});

it('keeps a quote and a backslash of an address inside the mask', () => {
    const scene = HtmlScene.start(Signs, { source: 'mask' });
    scene.expect(HtmlLocator.role('img', { name: 'Pinned' })).toHaveStyle({ maskImage: 'url("/icons/pin%222%5Cleft.svg")' });
});

it.each([
    { file: { name: 'Dockerfile' }, icon: 'docker', by: 'its whole name' },
    { file: { name: 'Dockerfile.ts' }, icon: 'script', by: 'its ending' },
    { file: { name: 'index.d.ts' }, icon: 'types', by: 'its longest ending' },
    { file: { name: 'photo', type: 'Image/SVG+xml; charset=utf-8' }, icon: 'picture', by: 'the family of its type' },
    { file: { name: 'feed', type: 'application/atom+xml' }, icon: 'markup', by: 'the format its type is written in' },
    { file: { name: 'constructor' }, icon: 'file', by: 'nothing' },
    { file: { name: 'src', folder: 'expanded' as const }, icon: 'open source', by: 'the name of a folder' },
    { file: { name: 'docs.ts', folder: 'collapsed' as const }, icon: 'folder', by: 'being a folder' },
])('finds the icon of $file.name by $by', ({ file, icon }) => {
    const getIcon = Icon.forFiles({
        fileNames: { Dockerfile: 'docker' },
        fileExtensions: { ts: 'script', 'd.ts': 'types' },
        mimeTypes: { 'image/*': 'picture', 'application/xml': 'markup' },
        folderNames: { src: { collapsed: 'source', expanded: 'open source' } },
        folder: { collapsed: 'folder', expanded: 'open folder' },
        file: 'file',
    });

    assert.strictEqual(getIcon(file), icon);
});
