use core::borrow::Borrow;
use core::cell::LazyCell;
use core::cmp::Ordering;
use core::{convert, iter};
use std::sync::Arc;

use fontdb::Database;
use jiff::ZonedDateTime;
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
use krilla::page::PageSettings;
use krilla::surface::Surface;
use krilla::tagging::TagTree;
use kurbo::{Point, Size};
use nonempty_collections::{IntoNonEmptyIterator, NonEmptyIterator as _, nev};
use pdf_oxide::compliance::validate_pdf_x;
use rasm_drawing::pages::{self, Destination, Page};
use rasm_drawing::{Resolution, Visibility};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::length::{Units, point_computer};
use validated::Validated;

use self::content::Drawing;
use self::standards::Standards;
use self::tagging::Leaves;
use crate::layers::{self, Group};
use crate::navigation::{self, Navigation};
use crate::{Document, PdfError, Refusal, Subject, measurement, metadata};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Options {
    pub application: Arc<str>,
    pub metadata: Metadata,
    pub created: ZonedDateTime,
    pub standards: Standards = Standards { .. },
    pub navigation: Navigation = Navigation { .. },
    pub measurement_unit: Units = Units::meter,
    pub attachments: Vec<EmbeddedFile> = Vec::new(),
    pub fonts: Arc<Database>,
    pub resolution: Option<Resolution> = None,
    pub tolerance: StrictlyPositiveFinite,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn author<I>(pages: I, options: &Options) -> Result<Document, PdfError>
where I: IntoNonEmptyIterator<Item: Borrow<Page>> {
    let held = pages.into_iter().collect::<Vec<_>>();
    let sheets = held.iter().map(Borrow::<Page>::borrow);
    let settings = standards::settings(&options.standards)?;
    let layering = settings.configuration.version().cmp(&PdfVersion::Pdf15);
    let mut document = opened(settings, options)?;
    let mut drawing = Drawing::new(options);
    let anchors = LazyCell::new(|| {
        sheets
            .clone()
            .enumerate()
            .map(|(index, sheet)| {
                (sheet.unit.get::<point_computer>(), navigation::label(&options.navigation.labels, index).filter(|text| !text.is_empty()).unwrap_or_else(|| format!("page {}", index + 1)))
            })
            .collect::<Vec<_>>()
    });
    let (groups, parts) = sheets
        .clone()
        .enumerate()
        .map(|(index, page)| {
            let located = |error: PdfError| (Subject::Page(index), error);
            let scale = page.unit.get::<point_computer>();
            let sized = Validated::from(extent(page.size * scale).map_err(located));
            let paper = page
                .viewports
                .iter()
                .map(|viewport| pages::paper(viewport.clone()))
                .collect::<Validated<Vec<_>, _>>()
                .map_err(|errors| errors.into_nonempty_iter().flat_map(convert::identity).map(|error| located(error.into())).collect());
            let linked = page
                .links
                .iter()
                .map(|link| {
                    let area = link.area.abs().scale_from_origin(scale);
                    let [left, top, right, bottom] = [area.x0, area.y0, area.x1, area.y1].map(f64::cast::<f32>);
                    let quad = geom::Rect::from_ltrb(left, top, right, bottom).ok_or(PdfError::Area(link.area))?;
                    let (target, alt) = match &link.destination {
                        Destination::Uri(uri) => (Target::Action(LinkAction::new(uri.to_string()).into()), uri.to_string()),
                        &Destination::Page { index: destination, area: anchor } => {
                            let (points, label) = anchors.get(destination).ok_or(PdfError::Page { index: destination, count: anchors.len() })?;
                            let Point { x, y } = anchor.unwrap_or_default().abs().scale_from_origin(*points).origin();
                            (Target::Destination(XyzDestination::new(destination, geom::Point::from_xy(x.cast::<f32>(), y.cast::<f32>())).into()), label.clone())
                        }
                    };
                    Ok::<_, PdfError>(Annotation::new_link(LinkAnnotation::new_with_quad_points(vec![quad.into()], target), Some(alt)))
                })
                .map(|link| link.map_err(located))
                .collect::<Validated<Vec<_>, _>>();
            let (size, paper, links) = sized.map3(paper, linked, |size, paper, links| (size, paper, links)).ok()?;
            let mut canvas = document.start_page_with(dimensioned(size));
            let mut surface = canvas.surface();
            surface.push_transform(&Transform::from_scale(scale.cast::<f32>(), scale.cast::<f32>()));
            let drawn = iter::chain(paper.iter().flatten(), &page.layers)
                .map(|layer| {
                    let mut leaves = Leaves::default();
                    let subjects = Subject::element(index, layer.name.clone());
                    let mut draw = |marked: &mut Surface<'_>| content::draw(marked, &layer.elements, page.size.to_rect(), &mut drawing, &mut leaves, &subjects);
                    let (group, outcome) = match (layering, layer.view) {
                        (Ordering::Less, Visibility::Visible) => (None, draw(&mut surface)),
                        (Ordering::Less, Visibility::Hidden) => (None, Validated::Good(())),
                        (Ordering::Equal | Ordering::Greater, view @ (Visibility::Visible | Visibility::Hidden)) => {
                            surface.push_isolated();
                            let outcome = draw(&mut surface);
                            surface.pop();
                            (Some(Group { name: layer.name.clone(), print: layer.print, view }), outcome)
                        }
                    };
                    outcome.map(|()| (group, (&layer.name, leaves)))
                })
                .collect::<Validated<(Vec<_>, Vec<_>), _>>();
            surface.pop();
            surface.finish();
            drawn.map(|(groups, layers)| (groups.into_iter().flatten().collect::<Vec<_>>(), tagging::part(layers, links.into_iter().map(|link| canvas.add_tagged_annotation(link))))).ok()
        })
        .collect::<Validated<(Vec<_>, Vec<_>), _>>()
        .ok()
        .map_err(|errors| PdfError::Refused(errors.into_nonempty_iter().flat_map(convert::identity).collect()))?;
    document.set_tag_tree(TagTree::from(parts));
    closed(document, sheets, &groups, options)
}

pub fn scan(tiff: &[u8], options: &Options) -> Result<Document, PdfError> {
    let settings = standards::settings(&options.standards)?;
    (!settings.enable_tagging).ok_or_else(|| KrillaError::Validation(vec![(ValidationError::MissingTagging, settings.configuration.validators())]))?;
    let mut document = opened(settings, options)?;
    let mut resizer = fast_image_resize::Resizer::new();
    rasters::frames(tiff)?.into_iter().enumerate().try_for_each(|(index, frame)| {
        let (paper, raster) = frame?;
        let size = extent(paper)?;
        let image = rasters::image(&raster, rasters::target(&raster, paper, options.resolution), &mut resizer).map_err(|error| PdfError::Refused(nev![(Subject::Page(index), error)]))?;
        document.start_page_with(dimensioned(size)).surface().draw_image(image, size);
        Ok::<_, PdfError>(())
    })?;
    closed(document, [], &[], options)
}

fn opened(settings: SerializeSettings, options: &Options) -> Result<krilla::Document, PdfError> {
    let zoned = options.created.with_time_zone(TimeZone::UTC);
    let created = DateTime::new(zoned.year().checked_cast::<u16>().ok_or_else(|| PdfError::Year(zoned.year()))?)
        .month(zoned.month().cast_unsigned())
        .day(zoned.day().cast_unsigned())
        .hour(zoned.hour().cast_unsigned())
        .minute(zoned.minute().cast_unsigned())
        .second(zoned.second().cast_unsigned())
        .utc_offset_hour(0);
    let mut document = krilla::Document::new_with(settings);
    document.set_metadata(options.metadata.clone().creation_date(created));
    document.set_outline(Outline::new());
    options.attachments.iter().try_for_each(|file| {
        document
            .embed_file(EmbeddedFile { modification_date: file.modification_date.or(Some(created)), ..file.clone() })
            .ok_or_else(|| PdfError::Named { name: Arc::from(file.path.as_str()), refusal: Refusal::Attachment })
    })?;
    Ok(document)
}

fn closed<'page>(authored: krilla::Document, sheets: impl IntoIterator<Item = &'page Page> + Clone, groups: &[Vec<Group>], options: &Options) -> Result<Document, PdfError> {
    let mut structure = lopdf::Document::load_mem(&authored.finish()?)?;
    standards::close(&mut structure, &options.standards)?;
    groups.iter().any(|layers| !layers.is_empty()).then(|| layers::bind(&mut structure, groups, &options.application)).transpose()?;
    measurement::write(&mut structure, sheets.clone(), options.measurement_unit)?;
    navigation::write(&mut structure, &options.navigation)?;
    let identifiers = structure.page_iter().collect::<Vec<_>>();
    iter::zip(identifiers, sheets).try_for_each(|(identifier, sheet)| {
        metadata::edited_fields(&structure, structure.get_dictionary(identifier)?, &options.application, &sheet.fields, options.created.timestamp())?
            .map(|edited| structure.get_dictionary_mut(identifier).map(|dictionary| *dictionary = edited))
            .transpose()
            .map(|_| ())
    })?;
    let document = Document::from_structure(structure)?;
    match &options.standards.press {
        None => Ok(document),
        Some(press) => {
            let verdict = validate_pdf_x(&mut document.engine()?, press.level)?;
            verdict.is_compliant.then_some(document).ok_or(PdfError::Nonconforming { level: press.level, errors: verdict.errors })
        }
    }
}

fn dimensioned(size: geom::Size) -> PageSettings { PageSettings::new(size).with_trim_box(geom::Rect::from_xywh(0.0, 0.0, size.width(), size.height())) }

pub(crate) fn extent(size: Size) -> Result<geom::Size, PdfError> { geom::Size::from_wh(size.width.cast::<f32>(), size.height.cast::<f32>()).ok_or(PdfError::Area(size.to_rect())) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod content;
mod rasters;
pub mod standards;
mod tagging;
