use core::iter;
use std::io::Cursor;

use bytes::Bytes;
use calamine::{Data, Range, RangeDeserializerBuilder, Sheets, open_workbook_auto_from_rs};
use msoffice_crypto::Document;
use secrecy::{ExposeSecret as _, SecretString};
use serde_core::de::DeserializeOwned;

use crate::WorkbooksError;
use crate::cells::Value;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn open(bytes: Vec<u8>, password: Option<&SecretString>) -> Result<Sheets<Cursor<Bytes>>, WorkbooksError> {
    let bytes = match password {
        Some(secret) => match msoffice_crypto::classify(&bytes).document {
            Document::ExcelBinary | Document::Excel95Binary => msoffice_crypto::decrypt_binary_office(&bytes, secret.expose_secret()),
            _ => msoffice_crypto::decrypt_ooxml(&bytes, secret.expose_secret()),
        }?,
        None => bytes,
    };
    Ok(open_workbook_auto_from_rs(Cursor::new(Bytes::from(bytes)))?)
}

pub fn records<D, H>(mut range: Range<Data>, headers: &RangeDeserializerBuilder<'_, H>) -> Result<Vec<D>, WorkbooksError>
where
    D: DeserializeOwned,
    H: AsRef<str> + Clone,
{
    let (top, left) = range.start().unwrap_or_default();
    (top..=u32::MAX).take(range.height()).enumerate().try_for_each(|(index, row)| {
        iter::zip(&mut range[index], left..=u32::MAX).filter(|(cell, _)| matches!(cell, Data::DateTime(_) | Data::DateTimeIso(_) | Data::DurationIso(_))).try_for_each(|(cell, column)| {
            match Value::from_cell((row, column), cell)? {
                Value::DateTime(datetime) => *cell = Data::DateTimeIso(datetime.to_string()),
                Value::Duration(duration) => *cell = Data::DurationIso(duration.to_string()),
                Value::Integer(_) | Value::Number(_) | Value::Text(_) | Value::Boolean(_) | Value::Error(_) | Value::Empty => (),
            }
            Ok::<_, WorkbooksError>(())
        })
    })?;
    headers.from_range(&range).map_err(calamine::Error::De)?.enumerate().map(|(index, record)| record.map_err(|source| WorkbooksError::Record { index, source })).collect()
}
