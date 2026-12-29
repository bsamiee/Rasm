use std::collections::HashMap;
use std::collections::hash_map::Entry;

use hayro_syntax::object::dict::keys::{ALL_OFF, ALL_ON, ANY_OFF, ANY_ON, OCGS, OCMD, P, TYPE, VE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId};
use rasm_drawing::Visibility;

use crate::PdfError;
use crate::objects::{entry, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Membership<'document, F> {
    document: &'document lopdf::Document,
    visibility: F,
    anchor: Option<ObjectId>,
    expressions: HashMap<ObjectId, Option<bool>>,
}

impl<'document, F: Fn(ObjectId) -> Option<Visibility>> Membership<'document, F> {
    pub(super) fn new(document: &'document lopdf::Document, visibility: F, anchor: Option<ObjectId>) -> Self { Self { document, visibility, anchor, expressions: HashMap::new() } }

    // --- [MEMBERSHIP_DICTIONARIES]

    pub(super) fn resolve(&mut self, dictionary: &Dictionary) -> Result<Option<Dictionary>, PdfError> {
        let implied = !dictionary.has(TYPE) && (dictionary.has(VE) || dictionary.has(OCGS) && dictionary.has(P));
        (dictionary.has_type(OCMD) || implied).then(|| self.scope(dictionary)).transpose().map(Option::flatten)
    }

    fn scope(&mut self, dictionary: &Dictionary) -> Result<Option<Dictionary>, PdfError> {
        let visible = match dictionary.as_hashmap().get(VE) {
            Some(expression) => Some(self.expression(expression)?),
            None => self.policy(dictionary)?,
        };
        visible
            .map(|visible| {
                let anchor = (!visible).then(|| self.anchor.ok_or_else(|| pdf_oxide::Error::InvalidOperation("visibility expression has no optional content group".to_owned()))).transpose()?;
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
            })
            .transpose()
    }

    // --- [VISIBILITY]

    fn policy(&self, dictionary: &Dictionary) -> Result<Option<bool>, PdfError> {
        let raw = dictionary.as_hashmap().get(OCGS).unwrap_or(&Object::Null);
        let groups = match resolved(self.document, raw)? {
            Object::Array(groups) => Ok(groups.as_slice()),
            Object::Dictionary(_) => Ok(core::slice::from_ref(raw)),
            Object::Null => Ok(&[][..]),
            _ => Err(lopdf::Error::ObjectIdMismatch),
        }?;
        let (on, off) = groups.iter().try_fold((0_usize, 0_usize), |(on, off), group| {
            Ok::<_, lopdf::Error>(match (self.visibility)(group.as_reference()?) {
                Some(Visibility::Visible) => (on + 1, off),
                Some(Visibility::Hidden) => (on, off + 1),
                None => (on, off),
            })
        })?;
        let shown = match entry(self.document, dictionary, P)?.map(Object::as_name).transpose()? {
            Some(ALL_OFF) => Ok(on == 0),
            Some(ALL_ON) => Ok(off == 0),
            Some(ANY_OFF) => Ok(off > 0),
            Some(ANY_ON) | None => Ok(on > 0),
            Some(_) => Err(pdf_oxide::Error::InvalidOperation("unknown optional content membership policy".into())),
        }?;
        Ok((on + off < groups.len() || !dictionary.has_type(OCMD)).then_some(on + off == 0 || shown))
    }

    #[stacksafe::stacksafe]
    fn expression(&mut self, expression: &Object) -> Result<bool, PdfError> {
        match expression {
            Object::Reference(id) => match self.expressions.entry(*id) {
                Entry::Occupied(state) => state.get().ok_or_else(|| lopdf::Error::ReferenceCycle(*id).into()),
                Entry::Vacant(pending) => {
                    pending.insert(None);
                    let state = match self.document.get_object(*id)? {
                        Object::Dictionary(_) => (self.visibility)(*id) != Some(Visibility::Hidden),
                        nested => self.expression(nested)?,
                    };
                    self.expressions.insert(*id, Some(state));
                    Ok(state)
                }
            },
            Object::Array(items) => self.evaluate(items),
            _ => Err(pdf_oxide::Error::InvalidOperation("invalid optional content visibility expression".to_owned()).into()),
        }
    }

    fn evaluate(&mut self, items: &[Object]) -> Result<bool, PdfError> {
        let (operator, operands) = items.split_first().ok_or(lopdf::Error::ObjectIdMismatch)?;
        match (operator.as_name()?, operands) {
            (b"Not", [operand]) => self.expression(operand).map(|visible| !visible),
            (operator @ (b"And" | b"Or"), operands @ [_, _, ..]) => {
                let all = operator == b"And";
                operands.iter().map(|item| self.expression(item)).process_results(|mut values| values.all(|value| value == all)).map(|matched| matched == all)
            }
            _ => Err(pdf_oxide::Error::InvalidOperation("invalid optional content visibility expression operator or arity".to_owned()).into()),
        }
    }
}
