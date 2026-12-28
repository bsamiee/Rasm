use core::iter;
use std::borrow::Cow;
use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};

use hayro_interpret::{Image, ImageDrawProps, InterpreterCache, InterpreterSettings};
use hayro_syntax::object::dict::keys::{
    BASE_FONT, BITS_PER_COMPONENT, BPC, CHAR_PROCS, COLORSPACE, COMPONENTS, DCT_DECODE, DCT_DECODE_ABBREVIATION, DESCENDANT_FONTS, DEVICE_N, FILTER, FONT_DESC, FONT_FILE,
    FONT_FILE2, FONT_FILE3, G, IMAGE, INDEXED, JPX_DECODE, NONE, PATTERN, PROCESS, RESOURCES, SEPARATION, SHADING, SMASK, SUBTYPE, TO_UNICODE, TYPE3,
};
use hayro_syntax::object::{Array, Dict, Name, Object, ObjectIdentifier, Stream, dict_or_stream};
use hayro_syntax::page::{Page, Resources};
use hayro_syntax::xref::XRef;
use itertools::Itertools as _;
use kurbo::{Affine, Rect, Size};
use pdf_oxide::elements::ImageFormat;
use rasm_drawing::Resolution;
use uom::si::f64::LinearNumberDensity;
use uom::si::linear_number_density::per_inch;

use crate::document::POINTS_PER_INCH;
use crate::{Document, PdfError};

use super::geometry::{Capture, capture};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Inventory<'pdf> {
    pub size: Size,
    pub declarations: Vec<Scope<'pdf>>,
    pub images: Vec<ImagePlacement<'pdf>>,
}

#[derive(Debug, Clone)]
pub struct Scope<'pdf> {
    pub owner: Option<ObjectIdentifier>,
    pub resources: Resources<'pdf>,
}

#[derive(Debug, Clone)]
pub struct Font<'pdf> {
    pub scope: usize,
    pub name: Name<'pdf>,
    pub dictionary: Dict<'pdf>,
}

#[derive(Debug, Clone)]
pub struct ImagePlacement<'pdf> {
    pub source: Option<Stream<'pdf>>,
    pub pixels: [u32; 2],
    pub bits_per_component: Option<u8>,
    pub stencil: bool,
    pub transform: Affine,
    pub clip_bounds: Rect,
}

impl<'pdf> Inventory<'pdf> {
    pub fn fonts(&self) -> impl Iterator<Item = Font<'pdf>> {
        self.declarations.iter().enumerate().flat_map(|(scope, Scope { resources, .. })| {
            names(&resources.fonts).filter_map(move |name| resources.get_font(&name).map(|dictionary| Font { scope, name, dictionary }))
        })
    }

    #[must_use]
    pub fn spot_colorants(&self) -> BTreeSet<Name<'pdf>> {
        self.declarations
            .iter()
            .flat_map(|Scope { resources, .. }| {
                iter::chain(
                    names(&resources.color_spaces).filter_map(move |name| resources.get_color_space(&name)),
                    [
                        declared_colors(&resources.x_objects, &[COLORSPACE]),
                        declared_colors(&resources.shadings, &[COLORSPACE]),
                        declared_colors(&resources.patterns, &[SHADING, COLORSPACE]),
                    ]
                    .into_iter()
                    .flatten(),
                )
            })
            .flat_map(colorants)
            .filter(|name| !matches!(name.as_ref(), b"Cyan" | b"Magenta" | b"Yellow" | b"Black" | b"All" | NONE))
            .collect()
    }
}

impl<'pdf> Scope<'pdf> {
    pub fn images(&self) -> impl Iterator<Item = (Name<'pdf>, Stream<'pdf>)> {
        names(&self.resources.x_objects).filter_map(move |name| {
            let source = self.resources.get_x_object(&name)?;
            (source.dict().get::<Name<'_>>(SUBTYPE).as_deref() == Some(IMAGE)).then_some((name, source))
        })
    }
}

impl<'pdf> Font<'pdf> {
    #[must_use]
    pub fn base_name(&self) -> Option<Name<'pdf>> { self.dictionary.get(BASE_FONT) }

    #[must_use]
    pub fn is_subset(&self) -> bool {
        self.base_name().is_some_and(|name| matches!(name.as_ref().split_first_chunk::<7>(), Some(([tag @ .., b'+'], [_, ..])) if tag.iter().all(u8::is_ascii_uppercase)))
    }

    #[must_use]
    pub fn is_embedded(&self) -> bool {
        let program = self.dictionary.get::<Array<'_>>(DESCENDANT_FONTS).and_then(|descendants| descendants.iter::<Dict<'_>>().next());
        let program = program.as_ref().unwrap_or(&self.dictionary);
        match program.get::<Name<'_>>(SUBTYPE).as_deref() {
            Some(TYPE3) => program.get::<Dict<'_>>(CHAR_PROCS).is_some(),
            _ => program.get::<Dict<'_>>(FONT_DESC).is_some_and(|descriptor| [FONT_FILE, FONT_FILE2, FONT_FILE3].into_iter().any(|key| descriptor.get::<Stream<'_>>(key).is_some())),
        }
    }

    #[must_use]
    pub fn has_to_unicode(&self) -> bool { self.dictionary.get::<Stream<'_>>(TO_UNICODE).is_some() }
}

impl<'pdf> ImagePlacement<'pdf> {
    #[must_use]
    pub fn bounds(&self) -> Rect {
        let [width, height] = self.pixels.map(f64::from);
        self.transform.transform_rect_bbox(Size::new(width, height).to_rect())
    }

    #[must_use]
    pub fn clipped_bounds(&self) -> Option<Rect> {
        let clipped = self.bounds().intersect(self.clip_bounds);
        (self.transform.determinant() != 0.0 && clipped.is_finite() && !clipped.is_zero_area()).then_some(clipped)
    }

    #[must_use]
    pub fn resolution(&self) -> [Option<Resolution>; 2] {
        let [xx, xy, yx, yy, ..] = self.transform.as_coeffs();
        [xx.hypot(xy), yx.hypot(yy)].map(|axis| Resolution::try_new(LinearNumberDensity::new::<per_inch>(POINTS_PER_INCH / axis)).ok())
    }

    #[must_use]
    pub fn original(&self) -> Option<(ImageFormat, Cow<'pdf, [u8]>)> {
        let source = self.source.as_ref()?;
        let filter = match source.dict().get::<Object<'_>>(FILTER)? {
            Object::Name(name) => Some(name),
            Object::Array(filters) if filters.raw_iter().count() == 1 => filters.iter::<Name<'_>>().next(),
            _ => None,
        }?;
        let format = match filter.as_ref() {
            DCT_DECODE | DCT_DECODE_ABBREVIATION => Some(ImageFormat::Jpeg),
            JPX_DECODE => Some(ImageFormat::Jpeg2000),
            _ => None,
        }?;
        Some((format, source.raw_data()))
    }
}

// --- [IMAGES]

struct Images<'pdf> {
    xref: &'pdf XRef,
    sources: HashMap<ObjectIdentifier, Option<Stream<'pdf>>>,
    placements: Vec<ImagePlacement<'pdf>>,
}

impl<'pdf> Capture<'pdf> for Images<'pdf> {
    fn image(&mut self, image: Image<'pdf, '_>, props: ImageDrawProps<'pdf>, clip_bounds: Rect) {
        let (stream, stencil) = match &image {
            Image::Raster(image) => (image.stream(), false),
            Image::Stencil(image) => (image.stream(), true),
        };
        let bits_per_component = stream.dict().get::<u8>(BITS_PER_COMPONENT).or_else(|| stream.dict().get::<u8>(BPC)).or_else(|| stencil.then_some(1));
        self.placements.push(ImagePlacement {
            source: stream.dict().obj_id().and_then(|id| self.sources.entry(id).or_insert_with(|| self.xref.get(id)).clone()),
            pixels: [image.width(), image.height()],
            bits_per_component,
            stencil,
            transform: props.transform,
            clip_bounds,
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INVENTORY]

pub fn inventory<'pdf>(document: &'pdf Document, index: usize, settings: &InterpreterSettings) -> Result<Inventory<'pdf>, PdfError> {
    let page = document.page(index)?;
    let images = Images { xref: page.xref(), sources: HashMap::new(), placements: Vec::new() };
    let (size, images) = capture(page, &InterpreterCache::new(), settings.clone(), None, images)?;
    Ok(Inventory { size, declarations: scopes(page), images: images.placements })
}

// --- [DECLARATIONS]

fn names<'pdf>(dictionary: &Dict<'pdf>) -> impl Iterator<Item = Name<'pdf>> + use<'pdf> { dictionary.keys().sorted().dedup() }

fn declared_colors<'pdf>(category: &Dict<'pdf>, path: &'static [&'static [u8]]) -> impl Iterator<Item = Object<'pdf>> {
    names(category)
        .filter_map(move |name| category.get::<Object<'_>>(name))
        .filter_map(move |object| path.iter().try_fold(object, |owner, key| dict_or_stream(&owner)?.0.get::<Object<'_>>(key)))
}

fn scopes<'pdf>(page: &Page<'pdf>) -> Vec<Scope<'pdf>> {
    let mut pending = VecDeque::from([Scope { owner: page.raw().obj_id(), resources: page.resources().clone() }]);
    let mut visited = HashSet::from([page.raw().data().as_ptr()]);
    iter::from_fn(|| {
        let scope = pending.pop_front()?;
        let resources = &scope.resources;
        let state_forms = names(&resources.ext_g_states)
            .filter_map(|name| resources.get_ext_g_state(&name)?.get::<Dict<'_>>(SMASK)?.get::<Stream<'_>>(G).map(|stream| stream.dict().clone()));
        let font_programs = names(&resources.fonts).filter_map(|name| resources.get_font(&name)?.get::<Dict<'_>>(CHAR_PROCS)).flat_map(|programs| {
            names(&programs).filter_map(move |name| programs.get::<Stream<'_>>(name).map(|stream| stream.dict().clone()))
        });
        let owners = [&resources.x_objects, &resources.patterns, &resources.fonts]
            .into_iter()
            .flat_map(|dictionary| names(dictionary).filter_map(|name| dict_or_stream(&dictionary.get::<Object<'_>>(name)?).map(|(owner, _)| owner.clone())));
        pending.extend(
            owners
                .chain(state_forms)
                .chain(font_programs)
                .filter(|owner| visited.insert(owner.data().as_ptr()))
                .filter_map(|owner| owner.get::<Dict<'_>>(RESOURCES).map(|dictionary| Scope { owner: owner.obj_id(), resources: Resources::new(dictionary) })),
        );
        Some(scope)
    })
    .collect()
}

fn colorants(space: Object<'_>) -> Vec<Name<'_>> {
    let mut visited = HashSet::new();
    let leaf = iter::successors(space.into_array(), |space| {
        let mut members = space.flex_iter();
        match members.next::<Name<'_>>()?.as_ref() {
            INDEXED | PATTERN => members.next::<Array<'_>>().filter(|base| visited.insert(base.data().as_ptr())),
            _ => None,
        }
    })
    .last();
    let mut members = leaf.iter().flat_map(Array::iter::<Object<'_>>);
    match members.next().and_then(Object::into_name).as_deref() {
        Some(SEPARATION) => members.next().and_then(Object::into_name).into_iter().collect(),
        Some(DEVICE_N) => {
            let channels = members.next().and_then(Object::into_array);
            let process = members
                .nth(2)
                .and_then(Object::into_dict)
                .and_then(|attributes| attributes.get::<Dict<'_>>(PROCESS)?.get::<Array<'_>>(COMPONENTS))
                .map(|components| components.filter_iter::<Name<'_>>().collect::<BTreeSet<_>>())
                .unwrap_or_default();
            channels.iter().flat_map(Array::filter_iter::<Name<'_>>).filter(|name| !process.contains(name)).collect()
        }
        _ => Vec::new(),
    }
}
