use std::collections::HashMap;

use hayro_syntax::object::dict::keys::{ALL_OFF, ALL_ON, ANY_OFF, ANY_ON, OCGS, OCMD, P, TYPE, VE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId};
use pdf_oxide::optional_content::OcmdPolicy;
use rasm_drawing::Visibility;

use crate::PdfError;
use crate::objects::{entry, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Membership<'document, F> {
    document: &'document lopdf::Document,
    visibility: F,
    anchor: Option<ObjectId>,
    expressions: HashMap<ObjectId, bool>,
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
            Some(expression) => Some(self.expression(expression, 0)?),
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
        let declared = dictionary.as_hashmap().get(OCGS);
        let ids = declared
            .map(|object| match resolved(self.document, object)? {
                Object::Array(groups) => groups.iter().map(Object::as_reference).collect::<Result<Vec<_>, _>>(),
                Object::Dictionary(_) => object.as_reference().map(|id| vec![id]),
                Object::Null => Ok(Vec::new()),
                _ => Err(lopdf::Error::ObjectIdMismatch),
            })
            .transpose()?
            .unwrap_or_default();
        let active = ids.iter().filter_map(|&id| (self.visibility)(id)).collect::<Vec<_>>();
        let shown = |visibility| active.contains(&visibility);
        let policy = match entry(self.document, dictionary, P)?.map(Object::as_name).transpose()? {
            Some(ALL_OFF) => Ok(OcmdPolicy::AllOff),
            Some(ALL_ON) => Ok(OcmdPolicy::AllOn),
            Some(ANY_OFF) => Ok(OcmdPolicy::AnyOff),
            Some(ANY_ON) | None => Ok(OcmdPolicy::AnyOn),
            Some(_) => Err(pdf_oxide::Error::InvalidOperation("unknown optional content membership policy".into())),
        }?;
        Ok((active.len() < ids.len() || !dictionary.has_type(OCMD)).then(|| {
            active.is_empty()
                || match policy {
                    OcmdPolicy::AllOff => !shown(Visibility::Visible),
                    OcmdPolicy::AllOn => !shown(Visibility::Hidden),
                    OcmdPolicy::AnyOff => shown(Visibility::Hidden),
                    OcmdPolicy::AnyOn => shown(Visibility::Visible),
                }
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
                        nested => self.expression(nested, depth + 1)?,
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
