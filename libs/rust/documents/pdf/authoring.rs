use core::borrow::Borrow;
use core::{convert, iter};
use std::collections::BTreeMap;
use std::sync::Arc;

use fontdb::Database;
use jiff::Timestamp;
use jiff::tz::TimeZone;
use krilla::SerializeSettings;
use krilla::action::LinkAction;
use krilla::annotation::{Annotation, LinkAnnotation, Target};
use krilla::configure::{PdfVersion, ValidationError};
use krilla::destination::XyzDestination;
use krilla::embed::EmbeddedFile;
use krilla::error::KrillaError;
use krilla::geom::{self, Transform};
use krilla::metadata::{DateTime, Metadata};
use krilla::outline::Outline;
use krilla::page::{PageLabel, PageSettings};
use kurbo::{Affine, Point, Rect, Size, Vec2};
use nonempty_collections::{IntoNonEmptyIterator, NonEmptyIterator as _, nev};
use pdf_oxide::compliance::validate_pdf_x;
use rasm_drawing::pages::{self, Destination, Link, Page};
use rasm_drawing::{Element, Resolution, Side, Visibility};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::length::{Units, point_computer};
use validated::Validated;

use self::content::Drawing;
use self::standards::Standards;
use self::tagging::Marks;
use crate::layers::{self, Group};
use crate::measurement::rectilinear;
use crate::navigation::{self, Navigation};
use crate::placement::Boundary;
use crate::{Document, PdfError, Refusal, Subject, metadata};

// --- [MODULES] -------------------------------------------------------------------------

mod content;
pub mod layout;
#[cfg(feature = "office")]
pub mod office;
mod rasters;
pub mod standards;
mod tagging;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
pub struct Paper {
    pub surface: Option<geom::Size> = None,
    pub boxes: BTreeMap<Boundary, Option<geom::Rect>> = BTreeMap::new(),
    pub label: Option<PageLabel> = None,
}

impl Paper {
    fn settings(&self, size: geom::Size) -> PageSettings {
        let settings = PageSettings::new(self.surface.unwrap_or(size));
        let labeled = match &self.label {
            None => settings,
            Some(label) => settings.with_page_label(label.clone()),
        };
        self.boxes.iter().fold(labeled, |updated, (boundary, &bounds)| match boundary {
            Boundary::Media => updated.with_media_box(bounds),
            Boundary::Crop => updated.with_crop_box(bounds),
            Boundary::Trim => updated.with_trim_box(bounds),
            Boundary::Bleed => updated.with_bleed_box(bounds),
            Boundary::Art => updated.with_art_box(bounds),
        })
    }

    fn area(&self, page: Size, scale: f64) -> Rect {
        self.boxes.get(&Boundary::Media).copied().flatten().map_or_else(
            || self.surface.map_or(page.to_rect(), |size| Rect::new(0.0, 0.0, f64::from(size.width()) / scale, f64::from(size.height()) / scale)),
            |area| Rect::new(f64::from(area.left()), f64::from(area.top()), f64::from(area.right()), f64::from(area.bottom())).scale_from_origin(scale.recip()),
        )
    }
}

#[derive(Debug, Clone)]
pub struct Options {
    pub application: Option<Arc<str>> = None,
    pub metadata: Metadata,
    pub created: Option<Timestamp> = None,
    pub standards: Standards = Standards { .. },
    pub serializer: Option<SerializeSettings> = None,

    pub navigation: Navigation = Navigation { outline: Vec::new(), labels: Vec::new() },
    pub page_settings: BTreeMap<usize, Paper> = BTreeMap::new(),
    pub structure: Vec<Structure> = Vec::new(),
    pub measurement_unit: Option<Units> = Some(Units::meter),
    pub attachments: Vec<EmbeddedFile> = Vec::new(),

    pub fonts: Option<Arc<Database>> = None,
    pub resolution: Option<Resolution> = None,
    pub tolerance: StrictlyPositiveFinite,
}

impl Options {
    #[must_use]
    pub fn new(tolerance: StrictlyPositiveFinite) -> Self { Self { metadata: Metadata::new(), tolerance, .. } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAGES]

#[stacksafe::stacksafe]
pub fn author<I>(pages: I, options: &Options) -> Result<Document, PdfError>
where I: IntoNonEmptyIterator<Item: Borrow<Page>> {
    let held = pages.into_iter().collect::<Vec<_>>();
    let sheets = held.iter().map(Borrow::<Page>::borrow);
    page_indices(options, held.len())?;
    let measured = options.measurement_unit.is_some() && sheets.clone().any(|page| !page.viewports.is_empty());
    let settings = standards::settings(options, measured)?;
    let required = settings.configuration.validators().prohibits(&ValidationError::MissingTagging).is_some();
    let tagged = settings.enable_tagging;
    let layered = settings.configuration.version() >= PdfVersion::Pdf15;
    let mut marks = Marks::new(&options.structure)?;
    let mut document = opened(settings, options)?;
    let mut drawing = Drawing::new(options);
    let groups = sheets
        .clone()
        .enumerate()
        .map(|(index, page)| {
            let located = |error: PdfError| (Subject::Page(index), error);
            let scale = page.unit.get::<point_computer>();
            let sized = Validated::from(extent(page.size * scale).map(|size| dimensioned(size, options, index)).map_err(located));
            let paper = page
                .viewports
                .iter()
                .map(|viewport| pages::paper(viewport.clone()))
                .collect::<Validated<Vec<_>, _>>()
                .map_err(|errors| errors.into_nonempty_iter().flat_map(convert::identity).map(|error| located(error.into())).collect());
            let linked = page
                .links
                .iter()
                .enumerate()
                .map(|(position, link)| {
                    let description = marks.link([index, position]).map(|(description, _)| description);
                    let annotation = (description.is_some() || !required && options.structure.is_empty())
                        .ok_or_else(|| PdfError::from(TagError::Link { page: index, index: position, missing_description: true }))
                        .and_then(|()| annotated(link, scale, &held, &options.navigation, description));
                    annotation.map_err(located)
                })
                .collect::<Validated<Vec<_>, _>>();
            let (layout, paper, links) = sized.map3(paper, linked, |layout, paper, links| (layout, paper, links)).ok()?;
            let mut canvas = document.start_page_with(layout);
            let mut surface = canvas.surface();
            surface.push_transform(&Transform::from_scale(scale.cast::<f32>(), scale.cast::<f32>()));
            let area = options.page_settings.get(&index).map_or(page.size.to_rect(), |sheet| sheet.area(page.size, scale));
            let flattened = iter::zip(paper.iter(), &page.viewports).flat_map(|(layers, viewport)| layers.iter().map(|layer| (layer, viewport.boundary.is_some())));
            let sheet_layers = page.layers.iter().map(|layer| (layer, false));
            let drawn = iter::chain(flattened, sheet_layers)
                .enumerate()
                .filter(|(_, (layer, _))| layered || layer.view == Visibility::Visible)
                .map(|(position, (layer, clipped))| {
                    let (elements, boundary) = match (clipped, layer.elements.as_slice()) {
                        (true, [Element::Clip { region, keep: Side::Inside, elements }]) => (elements.as_slice(), Some(region)),
                        (_, elements) => (elements, None),
                    };
                    let subjects = Subject::element(index, &layer.name);
                    let ranges = marks.ranges(index, position, elements.len());
                    let (forms, painted) = ranges.fold((0, Validated::Good(())), |(count, previous), (range, slot)| {
                        let start = range.start;
                        let recorded = tagging::marked(&mut surface, slot, tagged, |group| {
                            layered.then(|| group.push_isolated());
                            let outcome = content::draw(group, &elements[range], (area, boundary), &mut drawing, &|offset| subjects(start + offset));
                            layered.then(|| group.pop());
                            outcome
                        });
                        (count + 1, previous.map2(recorded, |(), ()| ()))
                    });
                    painted.map(|()| layered.then(|| (Group { name: layer.name.clone(), print: layer.print, view: layer.view }, forms)))
                })
                .collect::<Validated<Vec<_>, _>>();
            surface.pop();
            surface.finish();
            links.into_iter().enumerate().for_each(|(position, link)| match marks.link([index, position]) {
                Some((_, id)) => *id = Some(canvas.add_tagged_annotation(link)),
                None => canvas.add_annotation(link),
            });
            drawn.map(|groups| groups.into_iter().flatten().collect()).ok()
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(|errors| PdfError::Refused(errors.into_nonempty_iter().flat_map(convert::identity).collect()))?;

    (!options.structure.is_empty()).then(|| marks.tree(&options.structure).map(|tree| document.set_tag_tree(tree))).transpose()?;
    closed(document, sheets, &groups, options)
}

fn annotated(link: &Link, scale: f64, held: &[impl Borrow<Page>], navigation: &Navigation, description: Option<&str>) -> Result<Annotation, PdfError> {
    let area = link.area.abs().scale_from_origin(scale);
    let [left, top, right, bottom] = [area.x0, area.y0, area.x1, area.y1].map(f64::cast::<f32>);
    let quad = geom::Rect::from_ltrb(left, top, right, bottom).ok_or(PdfError::Area(link.area))?;
    let (target, alt) = match &link.destination {
        Destination::Uri(uri) => (Target::Action(LinkAction::new(uri.to_string()).into()), uri.to_string()),
        &Destination::Page { index, area: anchor } => {
            let sheet = Borrow::<Page>::borrow(held.get(index).ok_or(PdfError::Page { index, count: held.len() })?);
            let Point { x, y } = anchor.unwrap_or_default().abs().scale_from_origin(sheet.unit.get::<point_computer>()).origin();
            let label = navigation::label(&navigation.labels, index).filter(|text| !text.is_empty()).unwrap_or_else(|| format!("page {}", index + 1));
            (Target::Destination(XyzDestination::new(index, geom::Point::from_xy(x.cast::<f32>(), y.cast::<f32>())).into()), label)
        }
    };
    Ok(Annotation::new_link(LinkAnnotation::new_with_quad_points(vec![quad.into()], target), Some(description.map_or(alt, str::to_owned))))
}

pub fn scan(tiff: &[u8], options: &Options) -> Result<Document, PdfError> {
    let settings = standards::settings(options, false)?;
    let required = settings.configuration.validators().prohibits(&ValidationError::MissingTagging).is_some();
    let tagged = settings.enable_tagging;
    (!required || !options.structure.is_empty()).ok_or_else(|| KrillaError::Validation(vec![(ValidationError::MissingTagging, settings.configuration.validators())]))?;
    let mut marks = Marks::new(&options.structure)?;
    let mut document = opened(settings, options)?;
    let mut resizer = fast_image_resize::Resizer::new();
    let count = rasters::frames(tiff)?.into_iter().enumerate().try_fold(0, |_, (index, frame)| {
        let (paper, raster) = frame?;
        let paper = paper?;
        let size = extent(paper)?;
        let image = rasters::image(&raster, rasters::target(&raster, paper, options.resolution), &mut resizer).map_err(|error| PdfError::Refused(nev![(Subject::Page(index), error)]))?;
        let mut canvas = document.start_page_with(dimensioned(size, options, index));
        tagging::marked(&mut canvas.surface(), marks.element([index, 0, 0]), tagged, |surface| {
            surface.draw_image(image, size);
            Validated::Good(true)
        })
        .ok()
        .map_err(PdfError::from)?;
        Ok::<_, PdfError>(index + 1)
    })?;
    page_indices(options, count)?;
    (!options.structure.is_empty()).then(|| marks.tree(&options.structure).map(|tree| document.set_tag_tree(tree))).transpose()?;
    closed(document, [], &[], options)
}

pub(crate) fn extent(size: Size) -> Result<geom::Size, PdfError> { geom::Size::from_wh(size.width.cast::<f32>(), size.height.cast::<f32>()).ok_or(PdfError::Area(size.to_rect())) }

fn dimensioned(size: geom::Size, options: &Options, index: usize) -> PageSettings {
    options.page_settings.get(&index).map_or_else(|| PageSettings::new(size).with_trim_box(geom::Rect::from_xywh(0.0, 0.0, size.width(), size.height())), |paper| paper.settings(size))
}

fn page_indices(options: &Options, count: usize) -> Result<(), PdfError> {
    options.page_settings.keys().next_back().copied().filter(|&index| index >= count).map_or(Ok(()), |index| Err(PdfError::Page { index, count }))
}

// --- [DOCUMENT]

fn opened(settings: SerializeSettings, options: &Options) -> Result<krilla::Document, PdfError> {
    let created = options
        .created
        .map(|stamp| {
            let date = stamp.to_zoned_datetime(TimeZone::UTC);
            Ok::<_, PdfError>(
                DateTime::new(date.year().checked_cast::<u16>().ok_or_else(|| PdfError::Year(date.year()))?)
                    .month(date.month().cast_unsigned())
                    .day(date.day().cast_unsigned())
                    .hour(date.hour().cast_unsigned())
                    .minute(date.minute().cast_unsigned())
                    .second(date.second().cast_unsigned())
                    .utc_offset_hour(0),
            )
        })
        .transpose()?;
    let outline = settings.configuration.validators().prohibits(&ValidationError::MissingDocumentOutline).is_some();
    let mut document = krilla::Document::new_with(settings);
    outline.then(|| document.set_outline(Outline::new()));
    let metadata = options.metadata.clone();
    document.set_metadata(match created {
        None => metadata,
        Some(date) => metadata.creation_date(date),
    });
    options.attachments.iter().try_for_each(|file| {
        document
            .embed_file(EmbeddedFile { modification_date: file.modification_date.or(created), ..file.clone() })
            .ok_or_else(|| PdfError::Named { name: Arc::from(file.path.as_str()), refusal: Refusal::Attachment })
    })?;
    Ok(document)
}

fn closed<'page>(authored: krilla::Document, sheets: impl IntoIterator<Item = &'page Page> + Clone, groups: &[Vec<(Group, usize)>], options: &Options) -> Result<Document, PdfError> {
    let application = options.application.as_deref().filter(|name| !name.trim().is_empty());
    let layered = groups.iter().any(|layers| !layers.is_empty());
    let navigated = !options.navigation.labels.is_empty() || !options.navigation.outline.is_empty();
    let measured = options.measurement_unit.filter(|_| sheets.clone().into_iter().any(|page| !page.viewports.is_empty()));
    let fields = sheets.clone().into_iter().any(|page| !page.fields.is_empty()).then(|| application.zip(options.created).ok_or(PdfError::PageFields)).transpose()?;
    let press = options.standards.press.as_ref();
    let bytes = authored.finish()?;
    let edit = |input: &[u8]| {
        let mut structure = lopdf::Document::load_mem(input)?;
        let identifiers = structure.page_iter().collect::<Vec<_>>();
        press.map(|standard| standards::close(&mut structure, standard, standards::archival(options))).transpose()?;
        layered.then(|| layers::bind(&mut structure, &identifiers, groups, application)).transpose()?;
        measured
            .map(|unit| {
                let pages = sheets.clone().into_iter().enumerate().map(|(index, page)| {
                    let scale = page.unit.get::<point_computer>();
                    let height = options.page_settings.get(&index).and_then(|paper| paper.surface).map_or_else(|| (page.size.height * scale).cast::<f32>(), |surface| surface.height());
                    (page, Affine::scale_non_uniform(scale, -scale).then_translate(Vec2::new(0.0, f64::from(height))))
                });
                rectilinear::write(&mut structure, &identifiers, pages, unit)
            })
            .transpose()?;
        navigated.then(|| navigation::write(&mut structure, &identifiers, &options.navigation)).transpose()?;
        fields.map(|credentials| write_fields(&mut structure, iter::zip(identifiers, sheets), credentials)).transpose()?;
        let document = Document::from_structure(structure)?;
        press
            .map(|standard| {
                let verdict = validate_pdf_x(document.reader()?, standard.level)?;
                verdict.errors.is_empty().ok_or(PdfError::Nonconforming { level: standard.level, errors: verdict.errors })
            })
            .transpose()?;
        Ok(document)
    };
    match (layered, navigated, measured, fields, press) {
        (false, false, None, None, None) => Document::new(bytes, None),
        _ => edit(&bytes),
    }
}

fn write_fields<'page>(structure: &mut lopdf::Document, sheets: impl Iterator<Item = (lopdf::ObjectId, &'page Page)>, (name, stamp): (&str, Timestamp)) -> Result<(), PdfError> {
    sheets.filter(|(_, page)| !page.fields.is_empty()).try_for_each(|(identifier, page)| {
        let edited = metadata::edited_fields(structure, structure.get_dictionary(identifier)?, name, &page.fields, stamp)?;
        edited.map(|dictionary| structure.objects.insert(identifier, dictionary.into()));
        Ok(())
    })
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use tagging::{Structure, TagError};
