use core::num::NonZero;
use std::collections::{BTreeMap, BTreeSet};

use hayro_syntax::object::dict::keys::{ACRO_FORM, ANNOTS, AP, AS, BTN, CO, FIELDS, FT, KIDS, N, OPT, PARENT, RECT, ROOT, SUBTYPE, WIDGET, XFA};
use hayro_syntax::page::Page;
use itertools::Itertools as _;
use kurbo::{Affine, Rect};
use lopdf::{Dictionary, Object, ObjectId};
use pdf_oxide::PdfDocument;
use pdf_oxide::editor::{DocumentEditor, FormDataImport, FormFieldValue, SaveOptions};
use pdf_oxide::extractors::forms::{FieldType, FieldValue, FormExtractor, FormField, field_flags};
use pdf_oxide::fdf::{FdfWriter, XfdfWriter};
use pdf_oxide::object::ObjectRef;
use pdf_oxide::signatures::{DocMdpPermission, certification_permission, count_signatures};
use pdf_oxide::xfa::{XfaConversionOptions, convert_xfa_document};

use super::annotations;
use crate::document::frame;
use crate::objects::{entry, nested, page_id, place, references};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Field<'document> {
    pub source: FormField,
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
        let fields = terminals(document.structure()?, document.reader()?)?.into_iter().filter(|field| field.flags.unwrap_or_default() & field_flags::NO_EXPORT == 0).filter(selected).collect();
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
    let mut fields = terminals(structure, document.reader()?)?.into_iter().map(|source| Field { source, widgets: Vec::new() }).collect::<Vec<_>>();
    let owners = fields.iter().enumerate().filter_map(|(index, field)| Some((identity(field.source.object_ref?), index))).collect::<BTreeMap<_, _>>();
    let locate = |(parent, widget): (Option<ObjectId>, Widget<'document>)| {
        let index = widget.object.and_then(|id| owners.get(&id)).or_else(|| owners.get(&parent?))?;
        Some((*index, widget))
    };
    let pages = (!owners.is_empty()).then(|| document.as_ref().pages().iter()).into_iter().flatten().enumerate();
    pages.filter(|(_, page)| page.raw().contains_key(ANNOTS)).try_for_each(|(page, sheet)| -> Result<(), PdfError> {
        let transform = frame(sheet).0;
        let items = annotations::listed(structure, structure.get_dictionary(page_id(sheet)?)?)?;
        let widgets = annotations::distinct(items).map(|item| placed_widget(structure, page, transform, item)).filter_map(Result::transpose);
        widgets.filter_map_ok(locate).process_results(|placed| placed.for_each(|(index, widget)| fields[index].widgets.push(widget)))?;
        Ok(())
    })?;
    Ok(fields)
}

pub fn fill<K>(document: &Document, values: impl IntoIterator<Item = (K, FormFieldValue)>, finish: Finish) -> Result<Document, PdfError>
where K: AsRef<str> {
    updated(document, finish, |editor| Ok(values.into_iter().try_for_each(|(name, value)| editor.set_form_field_value(name.as_ref(), value))?)).map(|(document, ())| document)
}

pub fn widget_rect(page: &Page<'_>, area: Rect) -> Result<pdf_oxide::geometry::Rect, PdfError> { annotations::enclosing(frame(page).0.inverse().transform_rect_bbox(crate::placement::area(area)?)) }

pub fn flatten(document: &Document, mut selected: impl FnMut(&FormField, &Widget<'_>) -> bool) -> Result<(Document, Vec<ObjectId>), PdfError> {
    let fields = read(document)?;
    let mut picked = BTreeMap::<_, BTreeSet<_>>::new();
    fields
        .iter()
        .flat_map(|field| field.widgets.iter().map(move |widget| (&field.source, widget)))
        .filter(|(source, widget)| selected(source, widget))
        .filter_map(|(_, widget)| Some((widget.page, widget.object?)))
        .for_each(|(page, id)| {
            picked.entry(page).or_default().insert(id);
        });
    let structure = document.structure()?;
    let xfa = nested(structure, structure.catalog()?, &[ACRO_FORM])?.is_some_and(|form| form.has(XFA));
    (!xfa || picked.is_empty()).ok_or_else(|| pdf_oxide::Error::InvalidOperation("selective flattening requires AcroForm fields independent of XFA".to_owned()))?;
    annotations::bake_selected(document, &picked, |prior, target, baked| {
        let locations = fields.iter().flat_map(|field| field.widgets.iter().filter_map(|widget| widget.object)).counts();
        let removed = baked.iter().copied().counts().into_iter().filter_map(|(id, count)| (locations.get(&id) == Some(&count)).then_some(id)).collect();
        fields.iter().try_for_each(|field| field.retain_value(&removed))?;
        trim_form(prior, target, removed).map_err(PdfError::from)
    })
}

impl Field<'_> {
    fn retain_value(&self, removed: &BTreeSet<ObjectId>) -> Result<(), pdf_oxide::Error> {
        let kept = |widget: &Widget<'_>| widget.object.is_none_or(|id| !removed.contains(&id));
        match (&self.source.field_type, &self.source.value) {
            (FieldType::Button, FieldValue::Name(state)) if state != "Off" && self.widgets.iter().any(kept) => {
                let active = |widget: &&Widget<'_>| widget.state == Some(state.as_bytes());
                let mut selected = self.widgets.iter().filter(active).peekable();
                (selected.peek().is_none() || selected.any(kept))
                    .ok_or_else(|| pdf_oxide::Error::InvalidOperation(format!("flattening the active button widget would leave field '{}' without its current state", self.source.full_name)))
            }
            _ => Ok(()),
        }
    }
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
    let revision = match finish {
        Finish::Interactive if !editor.is_modified() => document.clone(),
        Finish::Interactive => {
            let options = match NonZero::new(count_signatures(editor.source())?) {
                None => Ok(SaveOptions::full_rewrite()),
                Some(count) => match certification_permission(editor.source())? {
                    Some(DocMdpPermission::FormFill | DocMdpPermission::FormFillAndAnnotate) if !document.is_encrypted()? => Ok(SaveOptions::incremental()),
                    _ => Err(PdfError::Signed(count)),
                },
            }?;
            document.sealed(editor.save_to_bytes_with_options(options)?)?
        }
        Finish::Flattened => {
            annotations::unsigned(editor.source())?;
            let mut filled = editor.is_modified().then(|| DocumentEditor::from_bytes(editor.save_to_bytes()?)).transpose()?;
            flatten_native(document, filled.as_mut().unwrap_or(&mut editor))?.0
        }
    };
    Ok((revision, outcome))
}

fn flatten_native(document: &Document, editor: &mut DocumentEditor) -> Result<(Document, Vec<String>), PdfError> {
    editor.flatten_forms()?;
    let output = document.sealed(editor.save_to_bytes_with_options(SaveOptions::full_rewrite())?)?;
    Ok((output, editor.flatten_warnings().to_vec()))
}

// --- [FIELD_TREE] ----------------------------------------------------------------------

fn trim_form(prior: &lopdf::Document, target: &mut lopdf::Document, mut removed: BTreeSet<ObjectId>) -> Result<(), lopdf::Error> {
    match (!removed.is_empty()).then(|| nested(prior, prior.catalog()?, &[ACRO_FORM])).transpose()?.flatten() {
        None => Ok(()),
        Some(form) => {
            let fields = entry(prior, form, FIELDS)?.map(Object::as_array).transpose()?;
            let kept =
                fields.into_iter().flatten().map(|field| trim_node(prior, target, &mut removed, &mut BTreeSet::new(), field, false)).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
            let root = prior.trailer.get(ROOT)?.as_reference()?;
            let catalog = prior.get_dictionary(root)?;
            let mut form = form.clone();
            let calculations = entry(prior, &form, CO)?.map(Object::as_array).transpose()?;
            let remaining = |entry: &&Object| !matches!(entry, Object::Reference(id) if removed.contains(id));
            let order = calculations.into_iter().flatten().filter(remaining).cloned().collect::<Vec<_>>();
            place(&mut form, CO, (!order.is_empty()).then_some(Object::Array(order)));
            form.set(FIELDS, kept);
            match catalog.get(ACRO_FORM)? {
                Object::Reference(id) => target.set_object(*id, form),
                _ => {
                    let updated = target.objects.entry(root).or_insert_with(|| Object::Dictionary(catalog.clone()));
                    updated.as_dict_mut()?.set(ACRO_FORM, form);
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
    let (id, object) = prior.dereference(field)?;
    let original = object.as_dict()?;
    let button = entry(prior, original, FT)?.map(Object::as_name).transpose()?.map_or(button, |kind| kind == BTN);
    let kids = entry(prior, original, KIDS)?.map(Object::as_array).transpose()?;
    match kids {
        _ if id.is_some_and(|id| removed.contains(&id)) => Ok(None),
        None => Ok(Some(field.clone())),
        Some(kids) => {
            id.map(|id| path.insert(id).ok_or(lopdf::Error::ReferenceCycle(id))).transpose()?;
            let trimmed = kids
                .iter()
                .enumerate()
                .map(|(index, kid)| trim_node(prior, target, removed, path, kid, button).map(|kept| kept.map(|kept| (index, kept))))
                .filter_map(Result::transpose)
                .collect::<Result<Vec<_>, _>>()?;
            id.into_iter().for_each(|id| {
                path.remove(&id);
            });
            Ok(match &trimmed {
                deref!([]) if !kids.is_empty() => {
                    removed.extend(id);
                    None
                }
                _ if trimmed.iter().map(|(_, item)| item).eq(kids) => Some(field.clone()),
                _ => {
                    let mut updated = original.clone();
                    let options = button.then(|| entry(prior, original, OPT)).transpose()?.flatten().map(Object::as_array).transpose()?.filter(|options| options.len() == kids.len());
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
            })
        }
    }
}

fn terminals(structure: &lopdf::Document, engine: &PdfDocument) -> Result<Vec<FormField>, PdfError> {
    let fields = FormExtractor::extract_fields(engine)?;
    let identities = fields.iter().filter_map(|field| field.object_ref.map(identity)).collect::<BTreeSet<_>>();
    let is_terminal = |field: &FormField| -> Result<bool, lopdf::Error> {
        match field.object_ref.map(identity) {
            None => Ok(true),
            Some(id) => {
                let kids = entry(structure, structure.get_dictionary(id)?, KIDS)?.map(Object::as_array).transpose()?;
                Ok(!kids.into_iter().flat_map(|children| references(children)).any(|child| identities.contains(&child)))
            }
        }
    };
    fields.into_iter().filter_map(|field| is_terminal(&field).map(|terminal| terminal.then_some(field)).transpose()).collect::<Result<_, _>>().map_err(PdfError::from)
}

fn placed_widget<'document>(structure: &'document lopdf::Document, page: usize, transform: Affine, item: &'document Object) -> Result<Option<(Option<ObjectId>, Widget<'document>)>, lopdf::Error> {
    match structure.dereference(item) {
        Ok((object, Object::Dictionary(holder))) if entry(structure, holder, SUBTYPE)?.map(Object::as_name).transpose()? == Some(WIDGET) => {
            let parent = holder.as_hashmap().get(PARENT).filter(|value| !value.is_null()).map(Object::as_reference).transpose()?;
            let area = annotations::rectangle_of(structure, holder, RECT)?.map(|bounds| transform.transform_rect_bbox(bounds));
            let normal = nested(structure, holder, &[AP])?.map(|appearance| entry(structure, appearance, N)).transpose()?.flatten();
            let on_states = match normal {
                Some(Object::Dictionary(states)) => states.iter().map(|(state, _)| state.as_slice()).filter(|&state| state != b"Off").collect(),
                _ => BTreeSet::new(),
            };
            let state = entry(structure, holder, AS)?.map(Object::as_name).transpose()?;
            Ok(Some((parent, Widget { page, object, area, state, on_states, attributes: holder })))
        }
        Ok(_) | Err(lopdf::Error::ObjectNotFound(_)) => Ok(None),
        Err(error) => Err(error),
    }
}

const fn identity(reference: ObjectRef) -> ObjectId { (reference.id, reference.r#gen) }
