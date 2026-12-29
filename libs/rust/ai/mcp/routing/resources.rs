use core::cell::LazyCell;
use core::num::NonZero;
use std::collections::{BTreeMap, HashSet};

use bytes::Bytes;
use data_encoding::BASE64;
use derive_where::derive_where;
use futures::future::BoxFuture;
use futures::stream::BoxStream;
use futures::{FutureExt as _, Stream, StreamExt as _, TryFuture, TryFutureExt as _};
use iri_string::template::context::VarName;
use itertools::Itertools as _;
use percent_encoding::percent_decode_str;
use rmcp::model::{ArgumentInfo, CompletionContext, Resource, ResourceContents, ResourceTemplate};
use rmcp::transport::common::http_header::JSON_MIME_TYPE;
use rmcp::{ErrorData, Json};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_urlencoded::Deserializer;
use validated::Validated;

use super::{DeclarationError, RouterError, box_completer};
use crate::McpError;
use crate::errors::fail;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait IntoResourceContents {
    fn into_resource_contents(self, uri: String, mime: Option<String>) -> Result<Vec<ResourceContents>, ErrorData>;
}

pub(super) trait Route<A>: Send + Sync {
    fn read(&self, app: A, uri: &str, variables: &str) -> Result<BoxFuture<'static, Result<Vec<ResourceContents>, ErrorData>>, RouterError>;
    fn subscribe(&self, app: A, uri: &str, variables: &str) -> Result<BoxStream<'static, ()>, RouterError>;
    fn accepts(&self, uri: &str, variables: &str) -> Result<(), RouterError>;
}

impl IntoResourceContents for Vec<ResourceContents> {
    fn into_resource_contents(self, _: String, _: Option<String>) -> Result<Vec<ResourceContents>, ErrorData> { Ok(self) }
}

impl IntoResourceContents for String {
    fn into_resource_contents(self, uri: String, mime: Option<String>) -> Result<Vec<ResourceContents>, ErrorData> {
        Ok(vec![mime.into_iter().fold(ResourceContents::text(self, uri), ResourceContents::with_mime_type)])
    }
}

impl IntoResourceContents for Bytes {
    fn into_resource_contents(self, uri: String, mime: Option<String>) -> Result<Vec<ResourceContents>, ErrorData> {
        Ok(vec![mime.into_iter().fold(ResourceContents::blob(BASE64.encode(&self), uri), ResourceContents::with_mime_type)])
    }
}

impl<T> IntoResourceContents for Json<T>
where T: Serialize
{
    fn into_resource_contents(self, uri: String, mime: Option<String>) -> Result<Vec<ResourceContents>, ErrorData> {
        serde_json::to_string(&self.0).map_err(fail)?.into_resource_contents(uri, mime.or_else(|| Some(JSON_MIME_TYPE.to_owned())))
    }
}

impl<T, E> IntoResourceContents for Result<T, E>
where
    T: IntoResourceContents,
    ErrorData: From<E>,
{
    fn into_resource_contents(self, uri: String, mime: Option<String>) -> Result<Vec<ResourceContents>, ErrorData> { self?.into_resource_contents(uri, mime) }
}

struct Handler<R, S, P> {
    mime: Option<String>,
    read: R,
    subscribe: S,
    parameters: fn(&str, &str) -> Result<P, RouterError>,
}

impl<A, P, Read, Subscribe, R, S> Route<A> for Handler<Read, Subscribe, P>
where
    Read: Fn(A, P) -> R + Send + Sync,
    Subscribe: Fn(A, P) -> S + Send + Sync,
    R: Future<Output: IntoResourceContents> + Send + 'static,
    S: Stream<Item = ()> + Send + 'static,
{
    fn read(&self, app: A, uri: &str, variables: &str) -> Result<BoxFuture<'static, Result<Vec<ResourceContents>, ErrorData>>, RouterError> {
        let read = (self.read)(app, (self.parameters)(uri, variables)?);
        let uri = uri.to_owned();
        let mime = self.mime.clone();
        Ok(read.map(move |contents| contents.into_resource_contents(uri, mime)).boxed())
    }

    fn subscribe(&self, app: A, uri: &str, variables: &str) -> Result<BoxStream<'static, ()>, RouterError> {
        (self.parameters)(uri, variables).map(|parameters| (self.subscribe)(app, parameters).boxed())
    }

    fn accepts(&self, uri: &str, variables: &str) -> Result<(), RouterError> { (self.parameters)(uri, variables).map(drop) }
}

#[derive_where(Debug, Default)]
#[derive_where(skip_inner(Debug))]
pub struct ResourceRouter<A> {
    resources: Vec<(Resource, Box<dyn Route<A>>)>,
    templates: Vec<(ResourceTemplate, Box<dyn Fn(A, ArgumentInfo, Option<CompletionContext>) -> BoxFuture<'static, Result<Vec<String>, ErrorData>> + Send + Sync>, Box<dyn Route<A>>)>,
    lists: Vec<Box<dyn Fn(A, Option<String>, NonZero<usize>) -> BoxFuture<'static, Result<Vec<Resource>, ErrorData>> + Send + Sync>>,
}

impl<A> ResourceRouter<A>
where A: 'static
{
    #[must_use]
    pub fn resource<R, S>(mut self, resource: Resource, read: impl Fn(A) -> R + Send + Sync + 'static, subscribe: impl Fn(A) -> S + Send + Sync + 'static) -> Self
    where
        R: Future<Output: IntoResourceContents> + Send + 'static,
        S: Stream<Item = ()> + Send + 'static,
    {
        let mime = resource.mime_type.clone();
        let handler = Handler { mime, read: move |app, ()| read(app), subscribe: move |app, ()| subscribe(app), parameters: |_, _| Ok(()) };
        self.resources.push((resource, Box::new(handler)));
        self
    }

    #[must_use]
    pub fn template<P, R, S, Q>(
        mut self,
        template: ResourceTemplate,
        read: impl Fn(A, P) -> R + Send + Sync + 'static,
        subscribe: impl Fn(A, P) -> S + Send + Sync + 'static,
        complete: impl Fn(A, ArgumentInfo, Option<CompletionContext>) -> Q + Send + Sync + 'static,
    ) -> Self
    where
        P: DeserializeOwned + 'static,
        R: Future<Output: IntoResourceContents> + Send + 'static,
        S: Stream<Item = ()> + Send + 'static,
        Q: TryFuture<Ok = Vec<String>, Error: Into<ErrorData>> + Send + 'static,
    {
        let mime = template.mime_type.clone();
        let parameters = |uri: &str, variables: &str| {
            serde_path_to_error::deserialize(Deserializer::new(form_urlencoded::parse(variables.as_bytes()))).map_err(|source| RouterError::Variables { uri: uri.to_owned(), source })
        };
        self.templates.push((template, box_completer(complete), Box::new(Handler { mime, read, subscribe, parameters })));
        self
    }

    #[must_use]
    pub fn list<Q>(mut self, list: impl Fn(A, Option<String>, NonZero<usize>) -> Q + Send + Sync + 'static) -> Self
    where Q: TryFuture<Ok = Vec<Resource>, Error: Into<ErrorData>> + Send + 'static {
        self.lists.push(Box::new(move |app, after, limit| list(app, after, limit).map_err(Into::into).boxed()));
        self
    }
}

pub(super) struct Resources<A> {
    patterns: matchit::Router<(Box<dyn Route<A>>, Vec<(String, String)>, HashSet<String>)>,
    pub(super) lists: Vec<Box<dyn Fn(A, Option<String>, NonZero<usize>) -> BoxFuture<'static, Result<Vec<Resource>, ErrorData>> + Send + Sync>>,
    pub(super) declared: BTreeMap<String, (Resource, Box<dyn Route<A>>)>,
    pub(super) templates: BTreeMap<String, (ResourceTemplate, Box<dyn Fn(A, ArgumentInfo, Option<CompletionContext>) -> BoxFuture<'static, Result<Vec<String>, ErrorData>> + Send + Sync>)>,
}

impl<A> TryFrom<ResourceRouter<A>> for Resources<A> {
    type Error = RouterError;

    fn try_from(ResourceRouter { resources, templates, lists }: ResourceRouter<A>) -> Result<Self, RouterError> {
        let mut patterns = matchit::Router::new();
        let conflicts = resources
            .iter()
            .map(|(resource, _)| &resource.uri)
            .duplicates()
            .map(|uri| Err(DeclarationError::Route { pattern: uri.clone(), source: matchit::InsertError::Conflict { with: uri.clone() } }))
            .collect::<Validated<(), _>>();

        let templates = templates
            .into_iter()
            .map(|(template, complete, route)| {
                let (pattern, literals, variables) = translate(&template.uri_template)?;
                patterns.insert(pattern, (route, literals, variables)).map_err(|source| DeclarationError::Route { pattern: template.uri_template.clone(), source })?;
                Ok::<_, DeclarationError>((template.uri_template.clone(), (template, complete)))
            })
            .collect::<Validated<BTreeMap<_, _>, _>>();

        conflicts
            .map2(templates, |(), templates| Self { patterns, lists, declared: resources.into_iter().map(|(resource, route)| (resource.uri.clone(), (resource, route))).collect(), templates })
            .ok()
            .map_err(|errors| RouterError::Declarations { errors })
    }
}

impl<A> Resources<A> {
    pub(super) fn resolve<T>(&self, uri: &str, handler: impl FnOnce(&dyn Route<A>, &str) -> Result<T, RouterError>) -> Result<T, McpError> {
        let refuse = || McpError::ResourceNotFound { uri: uri.to_owned() };
        let (route, variables) = self.declared.get(uri).map_or_else(
            || -> Result<_, McpError> {
                let (path, query) = uri.split_once('?').unzip();
                let matchit::Match { value: (route, literals, names), params } = self.patterns.at(path.unwrap_or(uri)).map_err(|matchit::MatchError::NotFound| refuse())?;
                let pairs = LazyCell::new(|| query.into_iter().flat_map(|query| form_urlencoded::parse(query.as_bytes())).collect_vec());
                literals.iter().all(|(name, value)| pairs.iter().any(|(key, held)| key.as_ref() == name && held.as_ref() == value)).ok_or_else(refuse)?;
                let query_variables = query
                    .into_iter()
                    .flat_map(|query| query.split('&'))
                    .map(|pair| pair.split_once('=').map_or((pair, None), |(key, value)| (key, Some(value))))
                    .filter(|&(name, _)| names.contains(name));
                let mut variables = form_urlencoded::Serializer::new(String::new());
                params
                    .iter()
                    .map(|(name, value)| (name, Some(value)))
                    .chain(query_variables)
                    .try_for_each(|(name, encoded)| {
                        match encoded {
                            Some(value) => variables.append_pair(name, &percent_decode_str(value).decode_utf8()?),
                            None => variables.append_key_only(name),
                        };
                        Ok(())
                    })
                    .map_err(|source| RouterError::Encoding { uri: uri.to_owned(), source })?;
                Ok((route, variables.finish()))
            },
            |(_, route)| Ok((route, String::new())),
        )?;
        Ok(handler(route.as_ref(), &variables)?)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn translate(template: &str) -> Result<(String, Vec<(String, String)>, HashSet<String>), DeclarationError> {
    enum Part {
        Path,
        CatchAll,
        Query,
    }

    let refused = |expression: &str| DeclarationError::Template { template: template.to_owned(), expression: expression.to_owned() };
    let (head, body) = template.split_once('{').unzip();
    let head = head.unwrap_or(template);
    (!head.contains('}')).ok_or_else(|| refused(head))?;
    let (prefix, initial_query) = head.split_once('?').unzip();
    let required = initial_query.into_iter().flat_map(|pairs| form_urlencoded::parse(pairs.as_bytes()).into_owned()).collect_vec();
    let start = (prefix.unwrap_or(head).to_owned(), required, HashSet::new(), initial_query.map_or(Part::Path, |_| Part::Query));

    let (pattern, literals, variables, _) = body.into_iter().flat_map(|tail| tail.split('{')).try_fold(start, |(mut pattern, mut literals, mut variables, part), piece| {
        let (expression, literal) = piece.split_once('}').ok_or_else(|| refused(piece))?;
        (!literal.contains('}')).ok_or_else(|| refused(literal))?;
        let mut characters = expression.chars();
        let (operator, names) = match characters.next() {
            Some(sigil @ ('/' | '.' | '+' | '?' | '&')) => (Some(sigil), characters.as_str()),
            _ => (None, expression),
        };
        let listed = names.split(',');
        listed.clone().all(|name| VarName::new(name).is_ok()).ok_or_else(|| refused(expression))?;
        let (stem, search) = literal.split_once('?').unzip();
        let suffix = stem.unwrap_or(literal);
        let (next, pairs) = match (part, operator) {
            (Part::Path | Part::CatchAll, Some('?')) | (Part::Query, Some('&')) => {
                variables.extend(listed.map(str::to_owned));
                Ok((Part::Query, Some(literal)))
            }
            (Part::Path, None | Some('/' | '.' | '+')) if !names.contains(',') && (operator != Some('+') || suffix.is_empty()) => {
                pattern.extend(operator.filter(|&sigil| sigil != '+'));
                pattern.push('{');
                pattern.extend((operator == Some('+')).then_some('*'));
                pattern.push_str(names);
                pattern.push('}');
                pattern.push_str(suffix);
                let next = match (search, operator) {
                    (Some(_), _) => Part::Query,
                    (None, Some('+')) => Part::CatchAll,
                    (None, _) => Part::Path,
                };
                Ok((next, search))
            }
            (Part::Path | Part::CatchAll | Part::Query, _) => Err(refused(expression)),
        }?;
        literals.extend(pairs.into_iter().flat_map(|query| form_urlencoded::parse(query.as_bytes()).into_owned()));
        Ok::<_, DeclarationError>((pattern, literals, variables, next))
    })?;
    Ok((pattern, literals, variables))
}
