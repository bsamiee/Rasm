use core::num::NonZero;
use std::collections::{BTreeMap, BTreeSet};

use hayro_syntax::object::dict::keys::{ACRO_FORM, ANNOTS, AP, AS, BTN, CO, FIELDS, FT, KIDS, N, OPT, PARENT, RECT, ROOT, SUBTYPE, WIDGET, XFA};
use hayro_syntax::page::Page;
use kurbo::{Affine, Rect};
use lopdf::{Dictionary, Object, ObjectId};
use pdf_oxide::PdfDocument;
use pdf_oxide::editor::{DocumentEditor, FormDataImport, FormFieldValue, SaveOptions};
use pdf_oxide::extractors::forms::{FieldType, FieldValue, FormExtractor, FormField, field_flags};
use pdf_oxide::fdf::{FdfWriter, XfdfWriter};
use pdf_oxide::object::ObjectRef;
use pdf_oxide::signatures::{DocMdpPermission, certification_permission, count_signatures};
use pdf_oxide::xfa::{XfaConversionOptions, convert_xfa_document};

use crate::document::frame;
use crate::objects::{entry, nested, page_id, place, resolved};
use crate::{Document, PdfError};
use super::annotations;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Field<'document> {
    pub field: FormField,
    pub widgets: Vec<Widget<'document>>,
}

#[derive(Debug, Clone)]
pub struct Widget<'document> {
    pub page: usize,
    pub object: Option<ObjectId>,
    pub area: Option<Rect>,
    pub state: Option<&'document [u8]>,
    pub on_states: BTreeSet<&'document [u8]>,
    pub attributes: &'document Dictionary,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Finish {
    Interactive,
    Flattened,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DataFormat {
    Fdf,
    Xfdf,
}

impl DataFormat {
    pub fn export(self, document: &Document, selected: impl FnMut(&FormField) -> bool) -> Result<Vec<u8>, PdfError> {
        let fields = terminals(document.structure()?, &document.engine()?)?
            .into_iter()
            .filter(|field| field.flags.unwrap_or_default() & field_flags::NO_EXPORT == 0)
            .filter(selected)
            .collect();
        Ok(match self {
            Self::Fdf => FdfWriter::from_fields(fields).to_bytes()?,
            Self::Xfdf => XfdfWriter::from_fields(fields).to_bytes(),
        })
    }

    pub fn import(self, document: &Document, bytes: &[u8], finish: Finish) -> Result<(Document, FormDataImport), PdfError> {
        updated(document, finish, |editor| {
            Ok(match self {
                Self::Fdf => editor.import_form_data_fdf_bytes(bytes)?,
                Self::Xfdf => editor.import_form_data_xfdf_bytes(bytes)?,
            })
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read<'document>(document: &'document Document) -> Result<Vec<Field<'document>>, PdfError> {
    let structure = document.structure()?;
    let fields = terminals(structure, &document.engine()?)?;
    let mut placements = fields.iter().filter_map(|field| identity(field.object_ref).map(|id| (id, Vec::new()))).collect::<BTreeMap<_, _>>();
    let pages = (!placements.is_empty()).then(|| document.as_ref().pages().iter()).into_iter().flatten();
    let mut register = |(parent, widget): (Option<ObjectId>, Widget<'document>)| {
        let owner = widget.object.filter(|id| placements.contains_key(id)).or(parent);
        match owner.and_then(|id| placements.get_mut(&id)) {
            Some(widgets) => widgets.push(widget),
            None => (),
        }
    };
    pages.enumerate().try_for_each(|(page, sheet)| -> Result<(), PdfError> {
        let transform = frame(sheet).0;
        entry(structure, structure.get_dictionary(page_id(sheet)?)?, ANNOTS)?
            .map(Object::as_array)
            .transpose()?
            .into_iter()
            .flatten()
            .try_for_each(|item| {
                placed_widget(structure, page, transform, item)?.into_iter().for_each(&mut register);
                Ok(())
            })
    })?;
    Ok(fields
        .into_iter()
        .map(|field| Field { widgets: identity(field.object_ref).and_then(|id| placements.remove(&id)).unwrap_or_default(), field })
        .collect())
}

pub fn fill<K>(document: &Document, values: impl IntoIterator<Item = (K, FormFieldValue)>, finish: Finish) -> Result<Document, PdfError>
where K: AsRef<str> {
    updated(document, finish, |editor| Ok(values.into_iter().try_for_each(|(name, value)| editor.set_form_field_value(name.as_ref(), value))?)).map(|(document, ())| document)
}

pub fn widget_rect(page: &Page<'_>, area: Rect) -> Result<pdf_oxide::geometry::Rect, PdfError> {
    let area = crate::placement::area(area)?;
    let raw = frame(page).0.inverse().transform_rect_bbox(area);
    let [x0, y0, x1, y1] = [raw.x0, raw.y0, raw.x1, raw.y1].map(f64::cast::<f32>);
    ([x0, y0, x1, y1].into_iter().all(f32::is_finite) && x0 < x1 && y0 < y1)
        .then(|| pdf_oxide::geometry::Rect::from_points(x0, y0, x1, y1)).ok_or(PdfError::Area(area))
}

pub fn flatten(document: &Document, mut selected: impl FnMut(&FormField, &Widget<'_>) -> bool) -> Result<(Document, Vec<ObjectId>), PdfError> {
    let fields = read(document)?;
    let mut picked = BTreeMap::<_, BTreeSet<_>>::new();
    fields.iter().for_each(|field| field.widgets.iter().filter(|widget| selected(&field.field, widget)).for_each(|widget| {
        widget.object.into_iter().for_each(|id| { picked.entry(widget.page).or_default().insert(id); });
    }));
    let prior = document.structure()?;
    let xfa = nested(prior, prior.catalog()?, &[ACRO_FORM])?.is_some_and(|form| form.has(XFA));
    (!xfa || picked.is_empty()).then_some(()).ok_or_else(|| pdf_oxide::Error::InvalidOperation("selective flattening requires AcroForm fields independent of XFA".to_owned()))?;
    annotations::bake_selected(document, &picked, |prior, target, baked| {
        let removed = baked.iter().copied().collect::<BTreeSet<_>>();
        fields.iter().filter(|field| field.field.field_type == FieldType::Button).try_for_each(|field| {
            let keeps = |widget: &Widget<'_>| !widget.object.is_some_and(|id| removed.contains(&id));
            let meaningful = match &field.field.value {
                FieldValue::Name(state) if state != "Off" => {
                    let active = |widget: &Widget<'_>| widget.state == Some(state.as_bytes());
                    !field.widgets.iter().any(|widget| active(widget) && !keeps(widget))
                        || !field.widgets.iter().any(keeps)
                        || field.widgets.iter().any(|widget| active(widget) && keeps(widget))
                }
                _ => true,
            };
            meaningful.then_some(()).ok_or_else(|| pdf_oxide::Error::InvalidOperation(format!("flattening the active button widget would leave field '{}' without its current state", field.field.full_name)))
        })?;
        trim_form(prior, target, removed).map_err(PdfError::from)
    })
}

pub fn flatten_all(document: &Document) -> Result<(Document, Vec<String>), PdfError> {
    let mut editor = document.editor()?;
    annotations::unsigned(editor.source())?;
    flatten_native(document, &mut editor)
}

pub fn convert_xfa(document: &Document, options: Option<XfaConversionOptions>) -> Result<Document, PdfError> {
    let mut engine = document.engine()?;
    annotations::unsigned(&engine)?;
    document.sealed(convert_xfa_document(&mut engine, options)?)
}

pub fn reset(document: &Document, selected: impl FnMut(&FormField) -> bool) -> Result<Document, PdfError> {
    updated(document, Finish::Interactive, |editor| {
        terminals(document.structure()?, editor.source())?
            .into_iter()
            .filter(|field| match field.field_type {
                FieldType::Text | FieldType::Choice => true,
                FieldType::Button => field.flags.unwrap_or_default() & field_flags::PUSH_BUTTON == 0,
                FieldType::Signature | FieldType::Unknown(_) => false,
            })
            .filter(selected)
            .try_for_each(|field| {
                let default = field.default_value.unwrap_or(FieldValue::None);
                (field.value != default).then(|| editor.set_form_field_value(&field.full_name, default.into())).transpose().map(|_| ())
            })?;
        Ok(())
    })
    .map(|(document, ())| document)
}

fn updated<T>(document: &Document, finish: Finish, edit: impl FnOnce(&mut DocumentEditor) -> Result<T, PdfError>) -> Result<(Document, T), PdfError> {
    let mut editor = document.editor()?;
    let outcome = edit(&mut editor)?;
    let revision = match (finish, editor.is_modified()) {
        (Finish::Interactive, false) => document.clone(),
        (finish, modified) => {
            let options = match NonZero::new(count_signatures(editor.source())?) {
                None => Ok(SaveOptions::full_rewrite()),
                Some(count) => match (finish, certification_permission(editor.source())?) {
                    (Finish::Interactive, Some(DocMdpPermission::FormFill | DocMdpPermission::FormFillAndAnnotate)) if !document.is_encrypted()? => Ok(SaveOptions::incremental()),
                    _ => Err(PdfError::Signed(count)),
                },
            }?;
            let mut ready = match (finish, modified) {
                (Finish::Flattened, true) => DocumentEditor::from_bytes(editor.save_to_bytes()?)?,
                _ => editor,
            };
            match finish {
                Finish::Flattened => flatten_native(document, &mut ready)?.0,
                Finish::Interactive => document.sealed(ready.save_to_bytes_with_options(options)?)?,
            }
        }
    };
    Ok((revision, outcome))
}

fn flatten_native(document: &Document, editor: &mut DocumentEditor) -> Result<(Document, Vec<String>), PdfError> {
    editor.flatten_forms()?;
    let output = document.sealed(editor.save_to_bytes_with_options(SaveOptions::full_rewrite())?)?;
    Ok((output, editor.flatten_warnings().to_vec()))
}

// --- [FIELD TREE] -----------------------------------------------------------------------

fn trim_form(prior: &lopdf::Document, target: &mut lopdf::Document, mut removed: BTreeSet<ObjectId>) -> Result<(), lopdf::Error> {
    match (!removed.is_empty()).then(|| nested(prior, prior.catalog()?, &[ACRO_FORM])).transpose()?.flatten() {
        None => Ok(()),
        Some(form) => {
            let fields = entry(prior, form, FIELDS)?.map(Object::as_array).transpose()?;
            let kept = fields.into_iter().flatten().map(|field| trim_node(prior, target, &mut removed, &mut BTreeSet::new(), field, false)).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
            let root = prior.trailer.get(ROOT)?.as_reference()?;
            let catalog = prior.get_dictionary(root)?;
            let mut form = form.clone();
            let calculations = entry(prior, &form, CO)?.map(Object::as_array).transpose()?.map(|entries| {
                entries.iter().filter(|entry| !entry.as_reference().is_ok_and(|id| removed.contains(&id))).cloned().collect::<Vec<_>>()
            });
            calculations.into_iter().for_each(|entries| place(&mut form, CO, (!entries.is_empty()).then_some(Object::Array(entries))));
            form.set(FIELDS, kept);
            match catalog.get(ACRO_FORM)?.as_reference() {
                Ok(id) => target.set_object(id, form),
                Err(_) => {
                    let mut catalog = catalog.clone();
                    catalog.set(ACRO_FORM, form);
                    target.set_object(root, catalog);
                }
            }
            Ok(())
        }
    }
}

#[stacksafe::stacksafe]
fn trim_node(
    prior: &lopdf::Document,
    target: &mut lopdf::Document,
    removed: &mut BTreeSet<ObjectId>,
    path: &mut BTreeSet<ObjectId>,
    field: &Object,
    button: bool,
) -> Result<Option<Object>, lopdf::Error> {
    let id = field.as_reference().ok();
    match id.filter(|id| removed.contains(id)) {
        Some(_) => return Ok(None),
        None => id.map(|id| path.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))).transpose()?,
    };
    let original = resolved(prior, field)?.as_dict()?;
    let button = entry(prior, original, FT)?.map(Object::as_name).transpose()?.map_or(button, |kind| kind == BTN);
    let kids = entry(prior, original, KIDS)?.map(Object::as_array).transpose()?;
    let updated = match kids {
        None => Some(field.clone()),
        Some(kids) => {
            let trimmed = kids.iter().enumerate().map(|(index, kid)| trim_node(prior, target, removed, path, kid, button).map(|kept| kept.map(|kept| (index, kept))))
                .filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
            match trimmed.is_empty() {
                true if !kids.is_empty() => {
                    removed.extend(id);
                    None
                }
                _ if trimmed.iter().map(|(_, item)| item).eq(kids) => Some(field.clone()),
                _ => {
                    let mut updated = original.clone();
                    let options = button.then(|| entry(prior, original, OPT)).transpose()?.flatten()
                        .map(Object::as_array).transpose()?.filter(|options| options.len() == kids.len());
                    options.into_iter().for_each(|options| updated.set(OPT, trimmed.iter().map(|(index, _)| options[*index].clone()).collect::<Vec<_>>()));
                    updated.set(KIDS, trimmed.into_iter().map(|(_, item)| item).collect::<Vec<_>>());
                    Some(match id {
                        Some(id) => {
                            target.set_object(id, updated);
                            field.clone()
                        }
                        None => Object::Dictionary(updated),
                    })
                }
            }
        }
    };
    id.into_iter().for_each(|id| { path.remove(&id); });
    Ok(updated)
}

fn terminals(structure: &lopdf::Document, engine: &PdfDocument) -> Result<Vec<FormField>, PdfError> {
    let fields = FormExtractor::extract_fields(engine)?;
    let identities = fields.iter().filter_map(|field| identity(field.object_ref)).collect::<BTreeSet<_>>();
    let is_terminal = |field: &FormField| -> Result<bool, lopdf::Error> {
        match identity(field.object_ref) {
            None => Ok(true),
            Some(id) => {
                let kids = entry(structure, structure.get_dictionary(id)?, KIDS)?.map(Object::as_array).transpose()?;
                Ok(!kids.into_iter().flatten().filter_map(|child| child.as_reference().ok()).any(|id| identities.contains(&id)))
            }
        }
    };
    fields.into_iter().filter_map(|field| is_terminal(&field).map(|terminal| terminal.then_some(field)).transpose()).collect::<Result<_, _>>().map_err(PdfError::from)
}

fn placed_widget<'document>(
    structure: &'document lopdf::Document,
    page: usize,
    transform: Affine,
    item: &'document Object,
) -> Result<Option<(Option<ObjectId>, Widget<'document>)>, lopdf::Error> {
    match structure.dereference(item) {
        Ok((object, Object::Dictionary(holder))) if entry(structure, holder, SUBTYPE)?.and_then(|value| value.as_name().ok()) == Some(WIDGET) => {
            let parent = holder.get(PARENT).ok().and_then(|parent| parent.as_reference().ok());
            let area = match entry(structure, holder, RECT)?.map(Object::as_array).transpose()?.map(Vec::as_slice) {
                Some([x0, y0, x1, y1]) => {
                    let [x0, y0, x1, y1] = [x0, y0, x1, y1].try_map(|value| resolved(structure, value)?.as_float_f64())?;
                    Some(transform.transform_rect_bbox(Rect::from_points((x0, y0), (x1, y1))))
                }
                _ => None,
            };
            let on_states = nested(structure, holder, &[AP])?
                .map(|appearance| entry(structure, appearance, N))
                .transpose()?
                .flatten()
                .and_then(|normal| normal.as_dict().ok())
                .into_iter()
                .flat_map(Dictionary::iter)
                .filter_map(|(state, _)| (state != b"Off").then_some(state.as_slice()))
                .collect();
            let state = entry(structure, holder, AS)?.map(Object::as_name).transpose()?;
            Ok(Some((parent, Widget { page, object, area, state, on_states, attributes: holder })))
        }
        Ok(_) | Err(lopdf::Error::ObjectNotFound(_)) => Ok(None),
        Err(error) => Err(error),
    }
}

fn identity(reference: Option<ObjectRef>) -> Option<ObjectId> { reference.map(|reference| (reference.id, reference.r#gen)) }
