use core::any::Any;
use core::error::Error;
use std::error::Report;
use std::io::{self, Read};

use opentelemetry_semantic_conventions::attribute::{ERROR_TYPE, EXCEPTION_MESSAGE, HTTP_REQUEST_METHOD, HTTP_RESPONSE_STATUS_CODE, OTEL_STATUS_CODE, URL_FULL};
use reqwest::blocking::{Client, Response};
use reqwest::{Method, StatusCode};
use tracing::Span;
use tracing::field::{self, Empty};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Downloader(pub Client);

impl typst_kit::downloader::Downloader for Downloader {
    fn stream(&self, _key: &dyn Any, url: &str) -> io::Result<(Option<usize>, Box<dyn Read>)> {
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
            .map_err(|error| failure(&span, io::Error::other(error)))?;

        let length = response.content_length().map(usize::try_from).transpose().map_err(|error| failure(&span, io::Error::other(error)))?;
        Ok((length, Box::new(Body { span, response })))
    }
}

struct Body {
    span: Span,
    response: Response,
}

impl Read for Body {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> { self.span.in_scope(|| self.response.read(buf)).map_err(|error| failure(&self.span, error)) }

    fn read_to_end(&mut self, buf: &mut Vec<u8>) -> io::Result<usize> { self.span.in_scope(|| self.response.read_to_end(buf)).map_err(|error| failure(&self.span, error)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn failure(span: &Span, error: io::Error) -> io::Error {
    let (status, error) = error.downcast::<reqwest::Error>().map_or_else(|error| (None, error), |error| (error.status(), io::Error::new(kind(&error), error)));
    match status {
        Some(status) => span.record(ERROR_TYPE, status.as_str()),
        None => span.record(ERROR_TYPE, field::debug(error.kind())),
    }
    .record(OTEL_STATUS_CODE, "error")
    .record(EXCEPTION_MESSAGE, field::display(Report::new(&error)));
    error
}

fn kind(error: &reqwest::Error) -> io::ErrorKind {
    match error.status() {
        Some(StatusCode::NOT_FOUND) => io::ErrorKind::NotFound,
        Some(_) => io::ErrorKind::Other,
        None if error.is_timeout() => io::ErrorKind::TimedOut,
        None => <dyn Error>::sources(error).find_map(|cause| cause.downcast_ref::<io::Error>()).map_or(io::ErrorKind::Other, io::Error::kind),
    }
}
