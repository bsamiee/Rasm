import { Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Case } from 'effect/ui/testing';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Composition, Entry, Portfolio } from '#/model/portfolio';
import { Site } from '#/site/site';
import { SiteState } from '#/site/state';

// --- [CONSTANTS] -----------------------------------------------------------------------

const missing = Option.getOrThrow(Schema.decodeUnknownOption(Asset.cases.image)(Api.locate(Asset.Stored.cases.image.make({ id: Asset.Id.make('5e0d6c1b-2a3f-4b8e-9c7d-6f5a4b3c2d1e'), name: 'missing-cover.png', size: 1000, mime: 'image/png', width: 1200, height: 900 }))));
const library = Entry.fields.id.make('7f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f');
const joints = Entry.fields.id.make('0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d');
const sheets = [Composition.fields.id.make('3c1f0e52-8a47-4d19-b6c3-2e5d7a9f1b04'), Composition.fields.id.make('9d2e4b61-5f38-4c07-a1d4-6b8c0e2f3a15')] as const;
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

const placedEncoded = {
    session: 'signedOut',
    published: {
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
    },
} as const;

const storedEncoded = {
    session: 'signedOut',
    published: {
        assets: {},
        portfolio: { name: '', introduction: '   ', entries: [{ id: library, kind: 'project', title: '', year: ' 2025 ', location: '', description: '', role: '', credits: 'Structure by Rasm Engineering  ' }] },
    },
} as const;

const baseProps = SiteState.Bootstrap.make({
    session: 'signedOut',
    published: {
        assets: {},
        portfolio: Portfolio.make({
            name: 'Studio Rasm',
            introduction: 'Housing, civic buildings, and studies of timber construction.',
            email: 'studio@example.com',
            entries: [
                Entry.make({ id: library, kind: 'project', title: 'Harbour Library', year: '2025', location: 'Bergen', description: 'A public library on a reclaimed quay.', role: 'Lead architect', credits: 'Structure by Rasm Engineering' }),
                Entry.make({ id: joints, kind: 'study', title: 'Timber Joints', year: '2024', description: 'Full-scale studies of reversible joints.', role: 'Research' }),
            ],
        }),
    },
});

const { layer } = AtomRegistry;

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteCases = Case.make(Site, {
    visitor: { props: baseProps, layer },
    signedIn: { props: SiteState.Bootstrap.make({ ...baseProps, session: 'signedIn' }), layer },
    empty: { props: SiteState.Bootstrap.make({ session: 'signedOut', published: { assets: {}, portfolio: Portfolio.make({}) } }), layer },
    storedBlanks: { props: Option.getOrThrow(Schema.decodeOption(SiteState.Bootstrap)(storedEncoded)), layer },
    storedPlacements: { props: Option.getOrThrow(Schema.decodeUnknownOption(SiteState.Bootstrap)(placedEncoded)), layer },
    carouselControls: {
        props: SiteState.Bootstrap.make({
            session: 'signedOut',
            published: {
                assets: { [missing.id]: missing },
                portfolio: Portfolio.make({
                    name: 'Studio Rasm',
                    entries: [
                        Entry.make({
                            id: library,
                            kind: 'project',
                            title: 'Harbour Library',
                            compositions: sheets.map((id) => ({ id, scale: 'full', align: 'center', items: [{ kind: 'image', asset: missing, role: 'drawing' }] })),
                        }),
                    ],
                }),
            },
        }),
        layer,
    },
    unavailableCover: {
        props: SiteState.Bootstrap.make({
            session: 'signedOut',
            published: {
                assets: { [missing.id]: missing },
                portfolio: Portfolio.make({
                    name: 'Studio Rasm',
                    entries: [Entry.make({ id: library, kind: 'project', title: 'Harbour Library', cover: { kind: 'image', asset: missing, role: 'drawing' } })],
                }),
            },
        }),
        layer,
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteCases };
