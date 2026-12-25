import { Layer, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { type Component, Router } from 'effect/ui';
import { Case } from 'effect/ui/testing';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Portfolio, PortfolioComposition } from '#/model/portfolio';
import { Site } from '#/site/page';
import { SiteRoute } from '#/site/route';

// --- [FIXTURES] ------------------------------------------------------------------------

const missingCover = Schema.decodeUnknownSync(Asset.cases.image)(Api.locate(Asset.Stored.cases.image.make({ id: Asset.Id.make('5e0d6c1b-2a3f-4b8e-9c7d-6f5a4b3c2d1e'), name: 'missing-cover.png', size: 1000, mime: 'image/png', width: 1200, height: 900 })));
const library = Portfolio.Entry.fields.id.make('7f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f');
const joints = Portfolio.Entry.fields.id.make('0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d');
const sheets = [PortfolioComposition.fields.id.make('3c1f0e52-8a47-4d19-b6c3-2e5d7a9f1b04'), PortfolioComposition.fields.id.make('9d2e4b61-5f38-4c07-a1d4-6b8c0e2f3a15')] as const;
const drawing = Asset.Stored.cases.image.make({ id: Asset.Id.make('6f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f'), name: 'harbour-section.png', size: 2048, mime: 'image/png', width: 1600, height: 1000 });
const set = Asset.Stored.cases.pdf.make({
    id: Asset.Id.make('a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'),
    name: 'drawing-set.pdf',
    size: 4096,
    mime: 'application/pdf',
    pages: [
        { width: 842, height: 595, label: 'A-101' },
        { width: 800, height: 600 },
    ],
});
const film = Asset.Stored.cases.video.make({ id: Asset.Id.make('b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e'), name: 'walkthrough.mp4', size: 8192, mime: 'video/mp4', width: 1920, height: 1080 });

const studio = {
    assets: {},
    portfolio: Portfolio.make({
        name: 'Studio Rasm',
        introduction: 'Housing, civic buildings, and studies of timber construction.',
        email: 'studio@example.com',
        entries: [
            Portfolio.Entry.make({ id: library, kind: 'project', title: 'Harbour Library', year: '2025', location: 'Bergen', description: 'A public library on a reclaimed quay.', role: 'Lead architect', credits: 'Structure by Rasm Engineering' }),
            Portfolio.Entry.make({ id: joints, kind: 'study', title: 'Timber Joints', year: '2024', description: 'Full-scale studies of reversible joints.', role: 'Research' }),
        ],
    }),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDocument = Schema.decodeSync(Portfolio.Data);

const at = (address: string, published: Component.Props<typeof Site>['published'], session: Component.Props<typeof Site>['session'] = 'signedOut') => ({
    props: { origin: 'https://studio.example', published, route: Option.getOrThrow(SiteRoute.parse(address)), session },
    layer: Layer.merge(AtomRegistry.layer, Router.memory({ routes: SiteRoute, url: address })),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteCases = Case.make(Site, {
    visitor: at('/', studio),
    signedIn: at('/', studio, 'signedIn'),
    project: at(SiteRoute.Work.href({ search: { project: joints } }), studio),
    unpublishedProject: at(SiteRoute.Work.href({ search: { project: Portfolio.Entry.fields.id.make('b7c8d9e0-f1a2-4b3c-8d4e-5f6a7b8c9d0e') } }), studio),
    unknownAddress: at('/works/harbour', studio),
    empty: at('/', { assets: {}, portfolio: Portfolio.make({}) }),
    storedBlanks: at('/', decodeDocument({ assets: {}, portfolio: { name: '', introduction: '   ', entries: [{ id: library, kind: 'project', title: '', year: ' 2025 ', location: '', description: '', role: '', credits: 'Structure by Rasm Engineering  ' }] } })),
    storedPlacements: at(
        '/',
        decodeDocument({
            assets: { [drawing.id]: Api.locate(drawing), [set.id]: Api.locate(set), [film.id]: Api.locate(film) },
            portfolio: {
                hero: { kind: 'image', assetId: drawing.id, role: 'photograph', framing: { mode: 'cover', x: 20, y: 80 }, alt: 'Reading room' },
                entries: [
                    {
                        id: library,
                        kind: 'project',
                        title: 'Harbour Library',
                        cover: { kind: 'image', assetId: drawing.id, role: 'drawing' },
                        compositions: [
                            {
                                id: sheets[0],
                                scale: 'medium',
                                align: 'left',
                                items: [
                                    { kind: 'pdf', assetId: set.id, page: 2, caption: 'Section' },
                                    { kind: 'video', assetId: film.id, poster: { assetId: drawing.id } },
                                ],
                            },
                        ],
                    },
                ],
            },
        }),
    ),
    carouselControls: at('/', {
        assets: { [missingCover.id]: missingCover },
        portfolio: Portfolio.make({ name: 'Studio Rasm', entries: [Portfolio.Entry.make({ id: library, kind: 'project', title: 'Harbour Library', compositions: sheets.map((id) => ({ id, scale: 'full', align: 'center', items: [{ kind: 'image', asset: missingCover, role: 'drawing' }] })) })] }),
    }),
    unavailableCover: at('/', { assets: { [missingCover.id]: missingCover }, portfolio: Portfolio.make({ name: 'Studio Rasm', entries: [Portfolio.Entry.make({ id: library, kind: 'project', title: 'Harbour Library', cover: { kind: 'image', asset: missingCover, role: 'drawing' } })] }) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteCases };
