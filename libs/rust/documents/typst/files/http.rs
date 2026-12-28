use core::any::Any;
use core::convert::identity;
use core::error::Error;
use std::error::Report;
use std::io::{self, ErrorKind, Read};

use opentelemetry_semantic_conventions::attribute::{ERROR_TYPE, EXCEPTION_MESSAGE, HTTP_REQUEST_METHOD, HTTP_RESPONSE_STATUS_CODE, OTEL_STATUS_CODE, URL_FULL};
use reqwest::blocking::{Client, Response};
use reqwest::{Method, StatusCode};
use tracing::Span;
use tracing::field::{self, Empty};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Downloader(pub Client);

impl Downloader {
    fn request(&self, url: &str) -> io::Result<(Option<usize>, Body)> {
        let span = tracing::info_span!(
            "request",
            otel.name = Method::GET.as_str(),
            otel.kind = "client",
            { OTEL_STATUS_CODE } = Empty,
            { HTTP_REQUEST_METHOD } = Method::GET.as_str(),
            { URL_FULL } = url,
            { HTTP_RESPONSE_STATUS_CODE } = Empty,
            { ERROR_TYPE } = Empty,
            { EXCEPTION_MESSAGE } = Empty
        );
        let response = span
            .in_scope(|| self.0.get(url).send())
            .inspect(|response| {
                span.record(HTTP_RESPONSE_STATUS_CODE, response.status().as_u16());
            })
            .and_then(Response::error_for_status)
            .map_err(transport_error)
            .inspect_err(|error| record_failure(&span, error))?;

        let length = response.content_length().and_then(|length| usize::try_from(length).ok());
        Ok((length, Body { span, response }))
    }
}

impl typst_kit::downloader::Downloader for Downloader {
    fn stream(&self, _key: &dyn Any, url: &str) -> io::Result<(Option<usize>, Box<dyn Read>)> {
        let (length, body) = self.request(url)?;
        Ok((length, Box::new(body)))
    }

    fn download(&self, _key: &dyn Any, url: &str) -> io::Result<Vec<u8>> {
        let (length, mut body) = self.request(url)?;
        let mut bytes = Vec::new();
        bytes
            .try_reserve_exact(length.unwrap_or_default())
            .map_err(io::Error::other)
            .inspect_err(|error| record_failure(&body.span, error))?;
        body.read_to_end(&mut bytes)?;
        Ok(bytes)
    }
}

struct Body {
    span: Span,
    response: Response,
}

impl Body {
    fn read_with<T>(&mut self, read: impl FnOnce(&mut Response) -> io::Result<T>) -> io::Result<T> {
        self.span
            .in_scope(|| read(&mut self.response))
            .map_err(|error| error.downcast::<reqwest::Error>().map_or_else(identity, transport_error))
            .inspect_err(|error| record_failure(&self.span, error))
    }
}

impl Read for Body {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> { self.read_with(|response| response.read(buf)) }

    fn read_to_end(&mut self, buf: &mut Vec<u8>) -> io::Result<usize> { self.read_with(|response| response.read_to_end(buf)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn record_failure(span: &Span, error: &io::Error) {
    let status = error.get_ref().and_then(|source| source.downcast_ref::<reqwest::Error>()).and_then(reqwest::Error::status);
    match status {
        Some(status) => span.record(ERROR_TYPE, status.as_str()),
        None => span.record(ERROR_TYPE, field::debug(error.kind())),
    }
    .record(OTEL_STATUS_CODE, "error")
    .record(EXCEPTION_MESSAGE, field::display(Report::new(error)));
}

fn transport_error(error: reqwest::Error) -> io::Error {
    let kind = match error.status() {
        Some(StatusCode::NOT_FOUND) => ErrorKind::NotFound,
        Some(_) => ErrorKind::Other,
        None if error.is_timeout() => ErrorKind::TimedOut,
        None => <dyn Error>::sources(&error)
            .find_map(|cause| cause.downcast_ref::<io::Error>())
            .map(io::Error::kind)
            .filter(|kind| *kind != ErrorKind::NotFound)
            .unwrap_or(ErrorKind::Other),
    };
    io::Error::new(kind, error)
}
