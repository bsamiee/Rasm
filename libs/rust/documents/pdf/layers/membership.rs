use std::collections::HashMap;

use hayro_syntax::object::dict::keys::{ALL_OFF, ALL_ON, ANY_OFF, ANY_ON, OCGS, OCMD, P, TYPE, VE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, Stream};
use rasm_drawing::Visibility;

use crate::objects::{entry, resolved};
use crate::PdfError;

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Membership<'document, F> {
    document: &'document lopdf::Document,
    visibility: F,
    anchor: Option<ObjectId>,
    expressions: HashMap<ObjectId, bool>,
}

impl<'document, F: Fn(ObjectId) -> Option<Visibility>> Membership<'document, F> {
    pub(super) fn new(document: &'document lopdf::Document, visibility: F, anchor: Option<ObjectId>) -> Self {
        Self { document, visibility, anchor, expressions: HashMap::new() }
    }

    #[stacksafe::stacksafe]
    pub(super) fn changed(&mut self, object: &Object) -> Result<Option<Object>, PdfError> {
        match object {
            Object::Dictionary(dictionary) => self.dictionary(dictionary).map(|patched| patched.map(Object::Dictionary)),
            Object::Stream(stream) => self.dictionary(&stream.dict).map(|changed| changed.map(|dict| Object::Stream(Stream { dict, ..stream.clone() }))),
            Object::Array(items) => {
                let changed = items.iter().enumerate().map(|(index, value)| self.changed(value).map(|replacement| replacement.map(|value| (index, value))))
                    .filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
                Ok((!changed.is_empty()).then(|| {
                    let mut patched = items.clone();
                    changed.into_iter().for_each(|(index, value)| patched[index] = value);
                    Object::Array(patched)
                }))
            }
            _ => Ok(None),
        }
    }

    fn dictionary(&mut self, dictionary: &Dictionary) -> Result<Option<Dictionary>, PdfError> {
        let policy = dictionary.get(P).and_then(Object::as_name).is_ok_and(|policy| [ALL_OFF, ALL_ON, ANY_OFF, ANY_ON].contains(&policy));
        let implied = !dictionary.has(TYPE) && (dictionary.has(VE) || (dictionary.has(OCGS) && policy));
        let membership = dictionary.has_type(OCMD) || implied;
        match membership {
            true => self.scope(dictionary),
            false => {
                let changed = dictionary.iter().map(|(key, value)| self.changed(value).map(|replacement| replacement.map(|value| (key.clone(), value))))
                    .filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
                Ok((!changed.is_empty()).then(|| {
                    let mut patched = dictionary.clone();
                    patched.as_hashmap_mut().extend(changed);
                    patched
                }))
            }
        }
    }

    fn scope(&mut self, dictionary: &Dictionary) -> Result<Option<Dictionary>, PdfError> {
        let visible = match dictionary.get(VE).ok() {
            Some(expression) => Some(self.expression(expression, 0)?),
            None => self.policy(dictionary)?,
        };
        visible.map(|visible| {
            let anchor = match visible {
                true => Ok(None),
                false => self.anchor.map(Some).ok_or_else(|| pdf_oxide::Error::InvalidOperation("visibility expression has no optional content group".to_owned())),
            }?;
            let mut normalized = dictionary.clone();
            normalized.remove(VE);
            normalized.set(TYPE, Object::Name(OCMD.to_vec()));
            match anchor {
                None => {
                    normalized.remove(OCGS);
                    normalized.remove(P);
                }
                Some(anchor) => {
                    let policy = match (self.visibility)(anchor) {
                        Some(Visibility::Hidden) => ALL_ON,
                        Some(Visibility::Visible) | None => ALL_OFF,
                    };
                    normalized.set(P, Object::Name(policy.to_vec()));
                    normalized.set(OCGS, anchor);
                }
            }
            Ok(normalized)
        }).transpose()
    }

    fn policy(&self, dictionary: &Dictionary) -> Result<Option<bool>, PdfError> {
        let declared = dictionary.get(OCGS).ok();
        let ids = declared.map(|object| match resolved(self.document, object)? {
            Object::Array(groups) => groups.iter().map(Object::as_reference).collect::<Result<Vec<_>, _>>(),
            Object::Dictionary(_) => object.as_reference().map(|id| vec![id]),
            Object::Null => Ok(Vec::new()),
            _ => Err(lopdf::Error::ObjectIdMismatch),
        }).transpose()?.unwrap_or_default();
        let active = ids.iter().filter_map(|&id| (self.visibility)(id)).collect::<Vec<_>>();
        let shown = |visibility| active.contains(&visibility);
        let policy = entry(self.document, dictionary, P)?.map(Object::as_name).transpose()?;
        Ok((active.len() < ids.len() || !dictionary.has_type(OCMD)).then(|| match policy {
            _ if active.is_empty() => true,
            Some(ALL_OFF) => !shown(Visibility::Visible),
            Some(ALL_ON) => !shown(Visibility::Hidden),
            Some(ANY_OFF) => shown(Visibility::Hidden),
            _ => shown(Visibility::Visible),
        }))
    }

    fn expression(&mut self, expression: &Object, depth: usize) -> Result<bool, PdfError> {
        (depth < 32).ok_or(lopdf::Error::RecursionLimit)?;
        match expression {
            Object::Reference(id) => match self.expressions.get(id) {
                Some(&visible) => Ok(visible),
                None => {
                    let resolved = self.document.get_object(*id)?;
                    let state = match resolved {
                        Object::Dictionary(_) => (self.visibility)(*id) != Some(Visibility::Hidden),
                        expression => self.expression(expression, depth + 1)?,
                    };
                    self.expressions.insert(*id, state);
                    Ok(state)
                }
            },
            Object::Array(items) => self.evaluate(items, depth),
            _ => Err(pdf_oxide::Error::InvalidOperation("invalid optional content visibility expression".to_owned()).into()),
        }
    }

    fn evaluate(&mut self, items: &[Object], depth: usize) -> Result<bool, PdfError> {
        let (operator, operands) = items.split_first().ok_or(lopdf::Error::ObjectIdMismatch)?;
        match (operator.as_name()?, operands) {
            (b"Not", [operand]) => self.expression(operand, depth + 1).map(|visible| !visible),
            (operator @ (b"And" | b"Or"), operands @ [_, _, ..]) => {
                let all = operator == b"And";
                operands.iter().map(|item| self.expression(item, depth + 1)).process_results(|mut values| values.all(|value| value == all)).map(|matched| matched == all)
            }
            _ => Err(pdf_oxide::Error::InvalidOperation("invalid optional content visibility expression operator or arity".to_owned()).into()),
        }
    }
}
