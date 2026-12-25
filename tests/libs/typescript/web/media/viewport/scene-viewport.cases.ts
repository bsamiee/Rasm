import { SceneViewport } from '@rasm/web-media/viewport/scene-viewport';
import { SurfaceValue } from '@rasm/web-media/viewport/surface-value';
import { Array, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { BoxGeometry, DoubleSide, Float32BufferAttribute, Mesh, MeshBasicNodeMaterial, PlaneGeometry, Scene, SphereGeometry } from 'three/webgpu';

// --- [FIXTURES] ------------------------------------------------------------------------

const front = SceneViewport.View.make({ polar: Math.PI / 2 });

const wall = (lean: number) => new Scene().add(new Mesh(new PlaneGeometry(2, 2 / Math.cos(lean)).rotateX(-lean), new MeshBasicNodeMaterial({ color: 0xff_ff_ff, side: DoubleSide })));

const box = () => {
    const faces = [0xff_00_00, 0x00_ff_00, 0xff_ff_ff, 0x00_00_00, 0x00_00_ff, 0xff_ff_00];
    return new Scene().add(
        new Mesh(
            new BoxGeometry(1, 1, 1),
            faces.map((color) => new MeshBasicNodeMaterial({ color })),
        ),
    );
};

const globe = () => {
    const geometry = new SphereGeometry(1, 128, 64);
    const position = geometry.getAttribute('position');
    const stress = Array.makeBy(position.count, (index) => Math.atan2(Math.hypot(position.getX(index), position.getY(index)), position.getZ(index)));
    return new Scene().add(new Mesh(geometry.setAttribute('stress', new Float32BufferAttribute(stress, 1)), new MeshBasicNodeMaterial({ color: 0xff_ff_ff })));
};

const triangle = `data:model/gltf+json,${encodeURIComponent(
    Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))({
        asset: { version: '2.0' },
        scene: 0,
        scenes: [{ nodes: [0] }],
        nodes: [{ mesh: 0 }],
        meshes: [{ primitives: [{ attributes: { POSITION: 0 } }] }],
        buffers: [{ byteLength: 36, uri: `data:application/octet-stream;base64,${new Uint8Array(Float32Array.of(-1, -1, 0, 1, -1, 0, 0, 1, 0).buffer).toBase64()}` }],
        bufferViews: [{ buffer: 0, byteLength: 36 }],
        accessors: [{ bufferView: 0, componentType: 5126, count: 3, type: 'VEC3', min: [-1, -1, 0], max: [1, 1, 0] }],
    }),
)}`;

const poster = { image: { mime: 'image/svg+xml', width: 4, height: 4 }, src: "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='4' height='4'><rect width='4' height='4' fill='lime'/></svg>", sources: [], alt: { _tag: 'Decorative' } } as const;

const shown = (scene: Scene) => ({ source: SceneViewport.Source.cases.Scene.make({ scene }), backend: 'webgl' as const, view: front });

const measured = (value: typeof SurfaceValue.Type, interval: number, origin = 0) => ({ ...shown(globe()), alt: 'Globe', view: SceneViewport.View.make({ polar: Math.PI / 2, scale: 1.6 }), styles: [SurfaceValue.lines({ value, interval, origin, every: 100, width: 8, ink: 'black' })] });

const toward = [0, 0, 1] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const SceneViewportCases = Case.make(SceneViewport, {
    turning: { props: { ...shown(box()), alt: 'Painted box' } },
    limited: { props: { ...shown(box()), alt: 'Painted box', view: SceneViewport.View.make({ polar: Math.PI / 2, limits: { azimuth: { minimum: -1, maximum: 1 } } }) } },
    loading: { props: { source: SceneViewport.Source.cases.Model.make({ src: triangle }), alt: 'Triangle', poster, view: front } },
    failing: { props: { source: SceneViewport.Source.cases.Model.make({ src: 'data:model/gltf+json,no%20model' }), alt: 'Broken model', poster } },
    contours: { props: { ...shown(wall(0)), alt: 'Upright wall', styles: [SurfaceValue.lines({ interval: 0.5, every: 100, width: 4, ink: 'var(--color-ink, oklch(0 0 0))' })] } },
    leaning: { props: { ...shown(wall(Math.PI / 3)), alt: 'Leaning wall', styles: [SurfaceValue.lines({ interval: 0.5, every: 100, width: 4, ink: 'black' })] } },
    crowded: { props: { ...shown(wall(0)), alt: 'Upright wall', styles: [SurfaceValue.lines({ interval: 0.036, every: 100, width: 4, ink: 'black' })] } },
    height: { props: measured(SurfaceValue.cases.Height.make({ axis: toward }), 0.8) },
    distance: { props: measured(SurfaceValue.cases.Distance.make({ from: toward }), 0.7) },
    stress: { props: measured(SurfaceValue.cases.Attribute.make({ name: 'stress' }), 0.6) },
    slope: { props: measured(SurfaceValue.cases.Slope.make({ axis: toward }), Math.PI / 6) },
    draft: { props: measured(SurfaceValue.cases.Draft.make({ axis: toward }), Math.PI / 5) },
    aspect: { props: measured(SurfaceValue.cases.Aspect.make({ axis: toward, north: [0, 1, 0] }), Math.PI / 3, Math.PI / 12) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SceneViewportCases };
