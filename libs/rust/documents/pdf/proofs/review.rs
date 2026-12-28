use core::{iter, ptr};
use core::num::NonZero;
use core::ops::Range;
use std::collections::BTreeMap;
use std::hash::{DefaultHasher, Hash, Hasher};

use derive_where::derive_where;
use image::imageops::{FilterType, resize};
use color::palette;
use image::RgbaImage;
use itertools::{EitherOrBoth, Itertools};
use kurbo::{Affine, Rect, Shape, Size};
use nonempty_collections::NEVec;
use pdf_oxide::document::ReadingOrder;
use pixel_diff::DiffOptions;
use similar::{Algorithm, DiffTag, capture_diff_slices};
use strict_num::NormalizedF64;
use unicode_segmentation::UnicodeSegmentation;

use super::overlay::{Overlay, Registration, overlay};
use super::{Appearance, Comparison, Difference, Raster, Renderer, difference_tiles, text};
use crate::extraction::text::{Matching, Text, pages};
use crate::placement::{Placement, area};
use crate::prepress::{Intent, Sheet, impose};
use crate::{Document, PdfError, Subject, frame};

// --- [VALUES] --------------------------------------------------------------------------

const GRID: u32 = 8;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Alignment {
    pub reading_order: ReadingOrder,
    pub matching: Matching,
    pub thumbnail_edge: NonZero<u16>,
    pub minimum_similarity: NormalizedF64,
}

impl Default for Alignment {
    fn default() -> Self {
        Self {
            reading_order: ReadingOrder::ColumnAware,
            matching: Matching { ignore_case: true, ignore_diacritics: true },
            thumbnail_edge: const { NonZero::new(96).unwrap() },
            minimum_similarity: NormalizedF64::new_clamped(0.5),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum PageMatch {
    Paired(Registration),
    Deleted(usize),
    Inserted(usize),
}

#[derive_where(Debug)]
pub struct Review<'document> {
    documents: [&'document Document; 2],
    pages: Vec<PageMatch>,
    #[derive_where(skip(Debug))]
    text: [Vec<Text>; 2],
    text_failures: [Vec<(Subject, PdfError)>; 2],
    ignored: BTreeMap<[usize; 2], Vec<Rect>>,
}

struct Evidence {
    signature: u64,
    terms: Vec<u64>,
    ink: [[u8; 3]; (GRID * GRID) as usize],
    size: Size,
}

struct Profile {
    evidence: Evidence,
    weight: f64,
}

impl<'document> Review<'document> {
    pub fn new(documents: [&'document Document; 2], anchors: &[Comparison<'_>], alignment: Alignment, raster: &Raster) -> Result<Self, PdfError> {
        let page_counts = documents.map(Document::page_count);
        anchors.iter().try_fold(None::<[usize; 2]>, |prior, anchor| {
            let pair = anchor.registration;
            prior.is_none_or(|[before, after]| pair.pages[0] > before && pair.pages[1] > after).ok_or(PdfError::Parts("review anchors must advance in both revisions"))?;
            let placed = pair.pages(documents)?;
            area(pair.window(placed.map(|(_, _, bounds)| bounds))?)?;
            Ok::<_, PdfError>(Some(pair.pages))
        })?;
        let [(before, before_failures), (after, after_failures)] = [0_usize, 1].map(|side| match pages(documents[side], 0..page_counts[side], alignment.reading_order) {
            Ok(pages) => pages.map(|page| page.map_err(Into::into)).partition_result::<Vec<_>, Vec<_>, _, _>(),
            Err(error) => (Vec::new(), vec![(Subject::Part(side), error)]),
        });
        let text = [before, after];
        let raster = Raster { appearance: Appearance::Screen { background: palette::css::WHITE }, ..raster.clone() };
        let mut renderers = documents.try_map(|document| Renderer::new(document, &raster))?;
        let mut scratch = RgbaImage::new(0, 0);
        let mut correspondence = Vec::new();
        gaps(page_counts.map(|end| 0..end), anchors.iter().map(|anchor| anchor.registration), |pair| pair.pages).try_for_each(|([old, new], anchor)| {
            let paired = match [&old, &new] {
                [old, new] if old.is_empty() || new.is_empty() => Vec::new(),
                [old, new] if old == new && ptr::eq(documents[0].as_ref(), documents[1].as_ref()) => old.clone().map(|index| [index; 2]).collect(),
                [old, new] => {
                    let spans = [old.clone(), new.clone()];
                    let evidence = [0_usize, 1].try_map(|side| signatures(&mut renderers[side], &text[side], spans[side].clone(), alignment, &mut scratch))?;
                    let frequencies = evidence.iter().flatten().flat_map(|page| page.terms.iter().copied()).counts();
                    let weight = |token| 1.0 / (frequencies[&token] as f64).sqrt();
                    let [before, after] = evidence.map(|pages| pages.into_iter().map(|evidence| Profile { weight: evidence.terms.iter().copied().map(weight).sum(), evidence }).collect::<Vec<_>>());
                    let gain = |before: &Profile, after: &Profile| alignment_gain(before, after, alignment.minimum_similarity.get(), weight);
                    let mut paired = Vec::new();
                    candidates([(&before, old.start), (&after, new.start)], gain, &mut paired);
                    paired
                }
            };
            correspondence.extend(rows([old, new], paired.into_iter()));
            correspondence.extend(anchor.map(PageMatch::Paired));
            Ok::<_, PdfError>(())
        })?;

        let ignored = anchors.iter().filter(|anchor| !anchor.ignored.is_empty()).map(|anchor| (anchor.registration.pages, anchor.ignored.to_vec())).collect();
        Ok(Self { documents, pages: correspondence, text, text_failures: [before_failures, after_failures], ignored })
    }

    #[must_use]
    pub fn pages(&self) -> &[PageMatch] { &self.pages }

    pub fn text(&self, options: text::Options) -> impl Iterator<Item = (usize, text::Change<'_>)> {
        self.pages.iter().copied().enumerate().filter_map(move |(row, entry)| {
            let indices = match entry {
                PageMatch::Paired(pair) => pair.pages.map(Some),
                PageMatch::Deleted(page) => [Some(page), None],
                PageMatch::Inserted(page) => [None, Some(page)],
            };
            let pages = [0_usize, 1].try_map(|side| match indices[side] {
                Some(index) => self.text[side].binary_search_by_key(&index, |page| page.index).ok().map(|position| core::slice::from_ref(&self.text[side][position])),
                None => Some(&[][..]),
            })?;
            let (crop, masks, inverse) = match entry {
                PageMatch::Paired(pair) => (pair.area, self.ignored.get(&pair.pages).map_or(&[][..], Vec::as_slice), pair.transforms.map(|transform| transform.inverse())),
                PageMatch::Deleted(_) | PageMatch::Inserted(_) => (None, &[][..], [Affine::IDENTITY; 2]),
            };
            let scope = inverse.map(|transform| {
                let path = |rect: Rect| transform * rect.abs().to_path(0.0);
                (crop.map(path), masks.iter().copied().map(path).collect::<Vec<_>>())
            });
            Some(text::selected(pages, options, move |side, passage| {
                let (window, excluded) = &scope[side];
                (window.is_none() && excluded.is_empty()) || passage.regions().any(|[first, _, opposite, _]| {
                    let midpoint = first.midpoint(opposite);
                    window.as_ref().is_none_or(|path| path.contains(midpoint)) && !excluded.iter().any(|path| path.contains(midpoint))
                })
            }).map(move |change| (row, change)))
        }).flatten()
    }

    #[must_use]
    pub fn text_failures(&self) -> [&[(Subject, PdfError)]; 2] { self.text_failures.each_ref().map(Vec::as_slice) }

    pub fn visual<'review, 'options>(
        &'review self,
        raster: &Raster,
        options: &'options DiffOptions,
    ) -> Result<impl Iterator<Item = Result<(usize, Difference), PdfError>> + use<'document, 'review, 'options>, PdfError> {
        let pairs = self.pages.iter().copied().enumerate().filter_map(|(row, entry)| match entry {
            PageMatch::Paired(registration) => Some((row, Comparison { registration, ignored: self.ignored.get(&registration.pages).map_or(&[], Vec::as_slice) })),
            PageMatch::Deleted(_) | PageMatch::Inserted(_) => None,
        });
        let rows = pairs.clone().map(|(row, _)| row).collect::<Vec<_>>();
        Ok(difference_tiles(self.documents, pairs.map(|(_, pair)| pair), raster, options)?.map(move |tile| tile.map(|(pair, difference)| (rows[pair], difference))))
    }

    pub fn overlay(&self, appearance: Overlay) -> Result<Document, PdfError> {
        let matched = self.pages.iter().filter_map(|entry| match entry {
            PageMatch::Paired(registration) => Some(*registration),
            PageMatch::Deleted(_) | PageMatch::Inserted(_) => None,
        });
        let mut matched = matched.peekable();
        let paired = matched.peek().is_some().then(|| overlay(self.documents, matched, appearance)).transpose()?;
        match paired {
            Some(paired) if paired.page_count() == self.pages.len() => Ok(paired),
            paired => {
                let mut pair_index = 0..;
                let sheets = self.pages.iter().map(|entry| {
                    let source = match *entry {
                        PageMatch::Paired(_) => paired.as_ref().zip(pair_index.next()).ok_or(PdfError::NoPagePairs)?,
                        PageMatch::Deleted(index) => (self.documents[0], index),
                        PageMatch::Inserted(index) => (self.documents[1], index),
                    };
                    let size = frame(source.0.page(source.1)?).1;
                    Ok(Sheet { size, placements: vec![Placement { source, .. }], intent: Intent::Omit, .. })
                }).collect::<Result<Vec<_>, PdfError>>()?;
                impose(&NEVec::try_from_vec(sheets).ok_or(PdfError::NoPagePairs)?)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EVIDENCE]

fn signatures(renderer: &mut Renderer<'_>, text: &[Text], span: Range<usize>, alignment: Alignment, rasterized: &mut RgbaImage) -> Result<Vec<Evidence>, PdfError> {
    let mut text = text[text.partition_point(|page| page.index < span.start)..].iter().peekable();
    span.map(|index| {
        let page = text.next_if(|page| page.index == index);
        let size = frame(renderer.document.page(index)?).1;
        renderer.render_fit_into(index, alignment.thumbnail_edge, rasterized)?;
        let sampled = resize(rasterized, GRID, GRID, FilterType::Triangle);
        let ink = core::array::from_fn(|i| {
            let i = i.saturating_cast::<u32>();
            let [r, g, b, _] = sampled[(i % GRID, i / GRID)].0;
            [r, g, b].map(|sample| u8::MAX - sample)
        });
        let canonical = page.map(|page| alignment.matching.key(page.as_ref())).unwrap_or_default();
        let signature = fingerprint((&canonical, rasterized.as_raw(), size.width.to_bits(), size.height.to_bits()));
        let terms = canonical.unicode_words().map(fingerprint).sorted_unstable().dedup().take((GRID * GRID).saturating_cast::<usize>()).collect();
        Ok(Evidence { signature, terms, ink, size })
    }).collect()
}

fn fingerprint(held: impl Hash) -> u64 {
    let mut state = DefaultHasher::new();
    held.hash(&mut state);
    state.finish()
}

fn alignment_gain(first: &Profile, second: &Profile, floor: f64, weight: impl Fn(u64) -> f64) -> f64 {
    let [a, b] = [first, second].map(|page| &page.evidence);
    let (lexical, visual_weight, geometry_weight): (f64, f64, f64) = match (a.terms.as_slice(), b.terms.as_slice()) {
        ([], _) | (_, []) => (0.0, 0.95, 0.05),
        (left, right) => {
            let overlap = left.iter().merge_join_by(right, |a, b| a.cmp(b)).filter_map(|terms| match terms {
                EitherOrBoth::Both(&term, _) => Some(weight(term)),
                EitherOrBoth::Left(_) | EitherOrBoth::Right(_) => None,
            }).sum::<f64>();
            (1.44 * overlap / (first.weight + second.weight), 0.24, 0.04)
        }
    };
    match lexical + visual_weight + geometry_weight {
        upper if upper <= floor => 0.0,
        _ => {
            let (difference, signal) = a.ink.as_flattened().iter().zip(b.ink.as_flattened()).fold((0_u32, 0_u32), |(difference, signal), (&left, &right)| {
                (difference + u32::from(left.abs_diff(right)), signal + u32::from(left.max(right)))
            });
            let appearance = 1.0 - f64::from(difference) / f64::from(signal.max(1));
            let ratio = |left: f64, right: f64| left.min(right) / left.max(right).max(f64::MIN_POSITIVE);
            let dimensions = ratio(a.size.width, b.size.width).min(ratio(a.size.height, b.size.height));
            visual_weight.mul_add(appearance, geometry_weight.mul_add(dimensions, lexical - floor))
        }
    }
}

// --- [SEQUENCE]

fn candidates(
    [before, after]: [(&[Profile], usize); 2],
    gain: impl Fn(&Profile, &Profile) -> f64 + Copy,
    paired: &mut Vec<[usize; 2]>,
) {
    let ranges = [before, after];
    let identities = ranges.map(|(sequence, _)| sequence.iter().map(|page| page.evidence.signature).counts());
    let unique = ranges.map(|(sequence, _)| sequence.iter().enumerate().filter_map(|(index, page)| {
        let signature = page.evidence.signature;
        identities.iter().all(|side| side.get(&signature) == Some(&1)).then_some((index, signature))
    }).unzip::<_, _, Vec<_>, Vec<_>>());
    let [old, new] = &unique;
    let exact = capture_diff_slices(Algorithm::Patience, &old.1, &new.1).into_iter().flat_map(|op| match op.as_tag_tuple() {
        (DiffTag::Equal, first, second) => Some(iter::zip(first, second).map(|(a, b)| [old.0[a], new.0[b]])),
        (DiffTag::Delete | DiffTag::Insert | DiffTag::Replace, ..) => None,
    }).flatten();
    gaps(ranges.map(|(sequence, _)| 0..sequence.len()), exact, |&pair| pair).for_each(|(span, anchor)| {
        let gap = [0_usize, 1].map(|side| (&ranges[side].0[span[side].clone()], ranges[side].1 + span[side].start));
        best(gap, gain, paired);
        paired.extend(anchor.map(|indices| [indices[0] + before.1, indices[1] + after.1]));
    });
}

fn best(
    [(before, first), (after, second)]: [(&[Profile], usize); 2],
    gain: impl Fn(&Profile, &Profile) -> f64 + Copy,
    paired: &mut Vec<[usize; 2]>,
) {
    let exact = |pages: (&Profile, &Profile)| pages.0.evidence.signature == pages.1.evidence.signature;
    let prefix = iter::zip(before, after).take_while(|&pages| exact(pages)).count();
    paired.extend((0..prefix).map(|index| [first + index, second + index]));
    let [before, after] = [&before[prefix..], &after[prefix..]];
    let [first, second] = [first + prefix, second + prefix];
    let suffix = iter::zip(before.iter().rev(), after.iter().rev()).take_while(|&pages| exact(pages)).count();
    let [old_end, new_end] = [before.len() - suffix, after.len() - suffix];

    match (&before[..old_end], &after[..new_end]) {
        ([], _) | (_, []) => {}
        ([only], after) => {
            let nearest = after.iter().enumerate().map(|(index, page)| (index, gain(only, page)))
                .filter(|&(_, benefit)| benefit > 0.0)
                .max_by(|(left, a), (right, b)| a.total_cmp(b).then_with(|| right.cmp(left)));
            paired.extend(nearest.map(|(index, _)| [first, second + index]));
        }
        (before, after) => {
            let pivot = before.len() / 2;
            let forward = scores(before[..pivot].iter(), after.iter(), gain);
            let reverse = scores(before[pivot..].iter().rev(), after.iter().rev(), gain);
            let center = pivot.saturating_mul(after.len()) / before.len();
            let cut = iter::zip(forward, reverse.into_iter().rev()).enumerate()
                .max_by(|(i, (a, b)), (j, (c, d))| (a + b).total_cmp(&(c + d)).then_with(|| j.abs_diff(center).cmp(&i.abs_diff(center))))
                .map_or(0, |(index, _)| index);
            best([(&before[..pivot], first), (&after[..cut], second)], gain, paired);
            best([(&before[pivot..], first + pivot), (&after[cut..], second + cut)], gain, paired);
        }
    }
    paired.extend((0..suffix).map(|index| [first + old_end + index, second + new_end + index]));
}

fn scores<'page, I>(
    before: impl Iterator<Item = &'page Profile>,
    after: I,
    gain: impl Fn(&Profile, &Profile) -> f64,
) -> Vec<f64>
where I: ExactSizeIterator<Item = &'page Profile> + Clone {
    let mut row = vec![0.0f64; after.len() + 1];
    before.for_each(|old| {
        let (mut northwest, mut west) = (0.0f64, 0.0f64);
        iter::zip(after.clone(), &mut row[1..]).for_each(|(new, north)| {
            let best = north.max(west).max(northwest + gain(old, new));
            (northwest, west) = (*north, best);
            *north = best;
        });
    });
    row
}

fn rows(
    ranges: [Range<usize>; 2],
    paired: impl Iterator<Item = [usize; 2]>,
) -> impl Iterator<Item = PageMatch> {
    gaps(ranges, paired, |&pair| pair).flat_map(|([old, new], pair)| {
        old.map(PageMatch::Deleted).chain(new.map(PageMatch::Inserted)).chain(pair.map(|pages| PageMatch::Paired(Registration { pages, .. })))
    })
}

fn gaps<T>(
    [old, new]: [Range<usize>; 2],
    anchors: impl Iterator<Item = T>,
    pages: impl Fn(&T) -> [usize; 2],
) -> impl Iterator<Item = ([Range<usize>; 2], Option<T>)> {
    anchors.map(Some).chain(iter::once(None)).scan([old.start, new.start], move |start, anchor| {
        let end = anchor.as_ref().map_or([old.end, new.end], &pages);
        let gap = [start[0]..end[0], start[1]..end[1]];
        *start = end.map(|index| index + usize::from(anchor.is_some()));
        Some((gap, anchor))
    })
}
