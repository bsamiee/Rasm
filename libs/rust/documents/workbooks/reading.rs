use core::iter;
use std::collections::HashMap;
use std::io::Cursor;

use bytes::Bytes;
use calamine::{Data, DeError, Range, RowDeserializer, Sheets, open_workbook_auto_from_rs};
use msoffice_crypto::Document;
use secrecy::{ExposeSecret as _, SecretString};
use serde_core::de::DeserializeOwned;

use crate::WorkbooksError;
use crate::cells::Value;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub enum Headers<'header, H = &'header str> {
    None,
    FirstRow,
    Selected(&'header [H]),
}

impl<H> Clone for Headers<'_, H> {
    fn clone(&self) -> Self { *self }
}

impl<H> Copy for Headers<'_, H> {}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn open(bytes: impl Into<Bytes>, password: Option<&SecretString>) -> Result<Sheets<Cursor<Bytes>>, WorkbooksError> {
    let bytes = bytes.into();
    let bytes = match password {
        Some(secret) => match msoffice_crypto::classify(&bytes).document {
            Document::ExcelBinary | Document::Excel95Binary => msoffice_crypto::decrypt_binary_office(&bytes, secret.expose_secret()),
            _ => msoffice_crypto::decrypt_ooxml(&bytes, secret.expose_secret()),
        }?
        .into(),
        None => bytes,
    };
    Ok(open_workbook_auto_from_rs(Cursor::new(bytes))?)
}

pub fn records<D, H>(mut range: Range<Data>, headers: Headers<'_, H>) -> Result<impl ExactSizeIterator<Item = Result<(u32, D), WorkbooksError>> + use<D, H>, WorkbooksError>
where
    D: DeserializeOwned,
    H: AsRef<str>,
{
    let origin = range.start();
    let (top, left) = origin.unwrap_or_default();
    let columns = (0..range.width()).collect::<Vec<_>>();
    let (heading, selection) = match headers {
        Headers::None => (None, None),
        Headers::FirstRow => (origin, None),
        Headers::Selected(selection) => (origin, Some(selection)),
    };
    let names: Option<Vec<String>> = heading
        .map(|at| {
            let first = &mut range[0];
            normalize(first, at)?;
            serde_path_to_error::deserialize(RowDeserializer::new(&columns, None, first, at)).map_err(|error| WorkbooksError::Read(calamine::Error::De(error.into_inner())))
        })
        .transpose()?;
    let columns = names.as_deref().zip(selection).map(|(names, selection)| select_columns(names, selection)).transpose().map_err(calamine::Error::De)?.unwrap_or(columns);

    let first = usize::from(names.is_some());
    Ok((first..range.height()).enumerate().map(move |(index, offset)| {
        let row = top + offset.saturating_cast::<u32>();
        let at = (row, left);
        let cells = &mut range[offset];
        normalize(cells, at)?;
        serde_path_to_error::deserialize(RowDeserializer::new(&columns, names.as_deref(), cells, at)).map(|value| (row, value)).map_err(|source| WorkbooksError::Record { index, row, source })
    }))
}

fn select_columns(names: &[String], selection: &[impl AsRef<str>]) -> Result<Vec<usize>, DeError> {
    let mut positions = HashMap::with_capacity(names.len());
    names.iter().enumerate().for_each(|(column, name)| {
        positions.entry(name.trim()).or_insert(column);
    });
    selection
        .iter()
        .map(|name| {
            let name = name.as_ref().trim();
            positions.get(name).copied().ok_or_else(|| DeError::HeaderNotFound(name.to_owned()))
        })
        .collect()
}

fn normalize(cells: &mut [Data], (row, left): (u32, u32)) -> Result<(), WorkbooksError> {
    iter::zip(left..=u32::MAX, cells).filter(|(_, data)| matches!(data, Data::DateTime(_) | Data::DateTimeIso(_) | Data::DurationIso(_))).try_for_each(|(column, data)| {
        let replacement = match Value::from_cell((row, column), data)? {
            Value::DateTime(datetime) => Some(Data::DateTimeIso(datetime.to_string())),
            Value::Duration(duration) => Some(Data::DurationIso(duration.to_string())),
            Value::Integer(_) | Value::Number(_) | Value::Text(_) | Value::Boolean(_) | Value::Error(_) | Value::Empty => None,
        };
        replacement.into_iter().for_each(|value| *data = value);
        Ok(())
    })
}
