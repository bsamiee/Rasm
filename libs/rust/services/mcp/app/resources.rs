use core::iter;
use core::num::NonZero;
use std::collections::{HashMap, HashSet};

use bytes::Bytes;
use data_encoding::BASE64;
use derive_where::derive_where;
use futures::future::BoxFuture;
use futures::stream::BoxStream;
use futures::{FutureExt as _, Stream, StreamExt as _, TryFuture, TryFutureExt as _};
use itertools::Itertools as _;
use percent_encoding::percent_decode_str;
use rmcp::model::{ArgumentInfo, CompletionContext, Resource, ResourceContents, ResourceTemplate};
use rmcp::transport::common::http_header::JSON_MIME_TYPE;
use rmcp::{ErrorData, Json};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_urlencoded::Deserializer;
use validated::Validated;

use super::{Completer, DeclarationError, RouterError, box_completer};
use crate::McpError;
use crate::error::fail;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait IntoResourceContents {
    fn into_resource_contents(self, uri: String, mime: Option<String>) -> Result<Vec<ResourceContents>, ErrorData>;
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

pub(super) type Handler<A, T> = Box<dyn Fn(A, &str, &str) -> Result<T, RouterError> + Send + Sync>;

pub(super) type List<A> = Box<dyn Fn(A, Option<String>, NonZero<usize>) -> BoxFuture<'static, Result<Vec<Resource>, ErrorData>> + Send + Sync>;

// --- [MODELS] --------------------------------------------------------------------------

pub(super) struct Route<A> {
    pub(super) read: Handler<A, BoxFuture<'static, Result<Vec<ResourceContents>, ErrorData>>>,
    pub(super) subscribe: Handler<A, BoxStream<'static, ()>>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive_where(Debug, Default)]
#[derive_where(skip_inner(Debug))]
pub struct ResourceRouter<A> {
    resources: Vec<(Resource, Route<A>)>,
    templates: Vec<(ResourceTemplate, Completer<A>, Route<A>)>,
    lists: Vec<List<A>>,
}

impl<A> ResourceRouter<A>
where A: 'static
{
    #[must_use]
    pub fn list<Q>(mut self, list: impl Fn(A, Option<String>, NonZero<usize>) -> Q + Send + Sync + 'static) -> Self
    where Q: TryFuture<Ok = Vec<Resource>, Error: Into<ErrorData>> + Send + 'static {
        self.lists.push(Box::new(move |app, after, limit| list(app, after, limit).map_err(Into::into).boxed()));
        self
    }

    #[must_use]
    pub fn resource<R, S>(mut self, resource: Resource, read: impl Fn(A) -> R + Send + Sync + 'static, subscribe: impl Fn(A) -> S + Send + Sync + 'static) -> Self
    where
        R: Future<Output: IntoResourceContents> + Send + 'static,
        S: Stream<Item = ()> + Send + 'static,
    {
        let mime = resource.mime_type.clone();
        self.resources.push((resource, route(mime, move |app, ()| read(app), move |app, ()| subscribe(app))));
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
        self.templates.push((template, box_completer(complete), route(mime, read, subscribe)));
        self
    }
}

pub(super) struct Resources<A> {
    patterns: matchit::Router<(Route<A>, Vec<(String, String)>, HashSet<String>)>,
    pub(super) lists: Vec<List<A>>,
    pub(super) declared: HashMap<String, (Resource, Route<A>)>,
    pub(super) templates: HashMap<String, (ResourceTemplate, Completer<A>)>,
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
                let (pattern, literals, names) = translate(&template.uri_template)?;
                patterns.insert(&pattern, (route, literals, names)).map_err(|source| DeclarationError::Route { pattern, source })?;
                Ok::<_, DeclarationError>((template.uri_template.clone(), (template, complete)))
            })
            .collect::<Validated<HashMap<_, _>, _>>();
        conflicts
            .map2(templates, |(), templates| Self { patterns, lists, declared: resources.into_iter().map(|(resource, route)| (resource.uri.clone(), (resource, route))).collect(), templates })
            .ok()
            .map_err(|errors| RouterError::Declarations { errors })
    }
}

impl<A> Resources<A> {
    pub(super) fn resolve<T>(&self, app: A, uri: &str, handler: impl FnOnce(&Route<A>) -> &Handler<A, T>) -> Result<T, McpError> {
        let refuse = || McpError::ResourceNotFound { uri: uri.to_owned() };
        let (route, variables) = if let Some((_, route)) = self.declared.get(uri) {
            (route, String::new())
        } else {
            let (path, query) = uri.split_once('?').map_or((uri, None), |(path, query)| (path, Some(query)));
            let matchit::Match { value: (route, literals, names), params } = self.patterns.at(path).map_err(|matchit::MatchError::NotFound| refuse())?;
            let pairs = query.into_iter().flat_map(|query| form_urlencoded::parse(query.as_bytes())).collect_vec();
            literals.iter().all(|(name, value)| pairs.contains(&(name.into(), value.into()))).ok_or_else(refuse)?;
            let query_variables = pairs.iter().filter(|(name, _)| names.contains(&**name));
            let variables = params
                .iter()
                .map(|(name, value)| percent_decode_str(value).decode_utf8().map(|value| (name, value)))
                .process_results(|path_variables| form_urlencoded::Serializer::new(String::new()).extend_pairs(path_variables).extend_pairs(query_variables).finish())
                .map_err(|source| RouterError::Encoding { uri: uri.to_owned(), source })?;
            (route, variables)
        };
        Ok(handler(route)(app, uri, &variables)?)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn route<A, P, R, S>(mime: Option<String>, read: impl Fn(A, P) -> R + Send + Sync + 'static, subscribe: impl Fn(A, P) -> S + Send + Sync + 'static) -> Route<A>
where
    P: DeserializeOwned + 'static,
    R: Future<Output: IntoResourceContents> + Send + 'static,
    S: Stream<Item = ()> + Send + 'static,
{
    let decode = |uri: &str, variables: &str| -> Result<P, RouterError> {
        serde_path_to_error::deserialize(Deserializer::new(form_urlencoded::parse(variables.as_bytes()))).map_err(|source| RouterError::Variables { uri: uri.to_owned(), source })
    };
    Route {
        read: Box::new(move |app, uri, variables| {
            let params = decode(uri, variables)?;
            let uri = uri.to_owned();
            let mime = mime.clone();
            Ok(read(app, params).map(move |contents| contents.into_resource_contents(uri, mime)).boxed())
        }),
        subscribe: Box::new(move |app, uri, variables| decode(uri, variables).map(|params| subscribe(app, params).boxed())),
    }
}

fn translate(template: &str) -> Result<(String, Vec<(String, String)>, HashSet<String>), DeclarationError> {
    let refuse = |expression: &str| DeclarationError::Template { template: template.to_owned(), expression: expression.to_owned() };
    let is_list = |names: &str| !names.is_empty() && !names.contains(['*', ':']);
    let is_single = |names: &str| is_list(names) && !names.contains(',');
    let mut pieces = template.split('{');
    let head = pieces.next().map(|literal| Ok((None, literal)));
    let tokens = iter::chain(head, pieces.map(|piece| piece.split_once('}').map(|(expression, literal)| (Some(expression), literal)).ok_or_else(|| refuse(piece))));
    let (mut pattern, mut literals, mut variables) = (String::new(), Vec::new(), HashSet::new());
    let mut closed = None::<&str>;
    for token in tokens {
        let (expression, literal) = token?;
        let split = expression.map(|expression| expression.split_at(usize::from(expression.starts_with(['+', '#', '.', '/', ';', '?', '&']))));
        match (expression, split, closed) {
            (None, _, _) => {}
            (_, Some((operator @ ("" | "/" | "."), names)), None) if is_single(names) => pattern.extend([operator, "{", names, "}"]),
            (_, Some(("+", names)), None) if is_single(names) && literal.is_empty() => pattern.extend(["{*", names, "}"]),
            (_, Some(("?", names)), None | Some("+")) | (_, Some(("&", names)), Some("?")) if is_list(names) => variables.extend(names.split(',').map(str::to_owned)),
            (Some(expression), _, _) => return Err(refuse(expression)),
        }
        let operator = split.map(|(operator, _)| operator);
        let opened = matches!(operator, Some("?" | "&")).then_some(("", literal)).or_else(|| literal.split_once('?'));
        pattern.push_str(&opened.map_or(literal, |(path, _)| path).replace('}', "}}"));
        literals.extend(opened.into_iter().flat_map(|(_, pairs)| form_urlencoded::parse(pairs.as_bytes()).into_owned()));
        closed = opened.map(|_| "?").or_else(|| (operator == Some("+")).then_some("+"));
    }
    Ok((pattern, literals, variables))
}
