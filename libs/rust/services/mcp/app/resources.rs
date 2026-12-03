use core::iter;
use core::num::NonZero;
use std::collections::HashMap;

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

#[derive(Default)]
struct Query {
    variables: Vec<String>,
    literals: Vec<(String, String)>,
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
    patterns: matchit::Router<(Route<A>, Query)>,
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
                let (pattern, query) = translate(&template.uri_template)?;
                patterns.insert(&pattern, (route, query)).map_err(|source| DeclarationError::Route { pattern, source })?;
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
            let matchit::Match { value: (route, Query { variables: names, literals }), params } = self.patterns.at(path).map_err(|matchit::MatchError::NotFound| refuse())?;
            let pairs = query.into_iter().flat_map(|query| form_urlencoded::parse(query.as_bytes()).into_owned()).collect_vec();
            literals.iter().all(|literal| pairs.contains(literal)).ok_or_else(refuse)?;
            let path_variables = params
                .iter()
                .map(|(name, value)| percent_decode_str(value).decode_utf8().map(|value| (name, value)))
                .collect::<Result<Vec<_>, _>>()
                .map_err(|source| RouterError::Encoding { uri: uri.to_owned(), source })?;
            let query_variables = pairs.iter().filter(|(name, _)| names.contains(name));
            (route, form_urlencoded::Serializer::new(String::new()).extend_pairs(path_variables).extend_pairs(query_variables).finish())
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
            let (uri, mime) = (uri.to_owned(), mime.clone());
            decode(&uri, variables).map(|params| read(app, params).map(move |contents| contents.into_resource_contents(uri, mime)).boxed())
        }),
        subscribe: Box::new(move |app, uri, variables| decode(uri, variables).map(|params| subscribe(app, params).boxed())),
    }
}

fn translate(template: &str) -> Result<(String, Query), DeclarationError> {
    let refuse = |expression: &str| DeclarationError::Template { template: template.to_owned(), expression: expression.to_owned() };
    let is_list = |names: &str| !names.is_empty() && !names.contains(['*', ':']);
    let is_single = |names: &str| is_list(names) && !names.contains(',');
    let mut pieces = template.split('{');
    let head = pieces.next().map(|literal| Ok((None, literal)));
    let mut tokens = iter::chain(head, pieces.map(|piece| piece.split_once('}').map(|(expression, literal)| (Some(expression), literal)).ok_or_else(|| refuse(piece))));
    let (pattern, query, _) = tokens.try_fold((String::new(), None::<Query>, None::<&str>), |(mut pattern, mut query, open), token| {
        let (braced, literal) = token?;
        let parts = braced.map(|expression| match expression.strip_prefix(['+', '#', '.', '/', ';', '?', '&']) {
            Some(names) => (expression, expression.chars().next(), names),
            None => (expression, None, expression),
        });
        let open = match (parts, &mut query, open) {
            (None, _, open) => open,
            (Some((_, operator @ (None | Some('/' | '.')), names)), None, None) if is_single(names) => {
                pattern.extend(operator);
                pattern.extend(["{", names, "}"]);
                None
            }
            (Some((expression, Some('+'), names)), None, None) if is_single(names) => {
                pattern.extend(["{*", names, "}"]);
                Some(expression)
            }
            (Some((_, Some('?'), names)), None, open) if is_list(names) => {
                query = Some(Query { variables: names.split(',').map(str::to_owned).collect(), literals: Vec::new() });
                open
            }
            (Some((_, Some('&'), names)), Some(Query { variables, .. }), open) if is_list(names) => {
                variables.extend(names.split(',').map(str::to_owned));
                open
            }
            (Some((expression, _, _)), _, _) => return Err(refuse(expression)),
        };
        match (&mut query, open, literal.split_once('?')) {
            (Some(Query { literals, .. }), _, _) => literals.extend(form_urlencoded::parse(literal.as_bytes()).into_owned()),
            (None, _, _) if literal.is_empty() => {}
            (None, Some(open), _) => return Err(refuse(open)),
            (None, None, Some((path, pairs))) => {
                pattern.push_str(&path.replace('}', "}}"));
                query = Some(Query { variables: Vec::new(), literals: form_urlencoded::parse(pairs.as_bytes()).into_owned().collect() });
            }
            (None, None, None) => pattern.push_str(&literal.replace('}', "}}")),
        }
        Ok((pattern, query, open))
    })?;
    Ok((pattern, query.unwrap_or_default()))
}
