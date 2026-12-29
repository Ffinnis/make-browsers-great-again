use crate::model::Id;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

const MAX_ENTRIES: usize = 2000;
const DAY_MS: f64 = 86_400_000.0;

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Visit {
    #[serde(default)]
    pub profile: Id,
    pub url: String,
    pub title: String,
    pub count: u32,
    pub last_ms: u64,
    #[serde(skip)]
    address_lower: String,
    #[serde(skip)]
    title_lower: String,
}

impl Visit {
    fn new(profile: Id, url: &str, now: u64) -> Self {
        Self {
            profile,
            url: url.to_string(),
            title: String::new(),
            count: 1,
            last_ms: now,
            address_lower: strip_scheme(url).to_lowercase(),
            title_lower: String::new(),
        }
    }

    fn ensure_lower(&mut self) {
        if self.address_lower.is_empty() && !self.url.is_empty() {
            self.address_lower = strip_scheme(&self.url).to_lowercase();
        }
        if self.title_lower.is_empty() && !self.title.is_empty() {
            self.title_lower = self.title.to_lowercase();
        }
    }
}

#[derive(Serialize, Deserialize, Default, Debug, Clone)]
pub struct History {
    pub visits: Vec<Visit>,
    #[serde(skip)]
    index: HashMap<(Id, String), usize>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Match {
    pub url: String,
    pub title: String,
    pub site_prefix: bool,
}

impl History {
    fn rebuild_index(&mut self) {
        self.index.clear();
        self.index.reserve(self.visits.len());
        for (i, v) in self.visits.iter_mut().enumerate() {
            v.ensure_lower();
            self.index.insert((v.profile, v.url.clone()), i);
        }
    }

    fn ensure_index(&mut self) {
        if self.index.len() != self.visits.len() {
            self.rebuild_index();
        }
    }

    pub fn prepare(&mut self) {
        self.rebuild_index();
    }

    pub fn record(&mut self, profile: Id, url: &str, now: u64) -> bool {
        if !(url.starts_with("https://") || url.starts_with("http://")) {
            return false;
        }
        self.ensure_index();
        if let Some(&idx) = self.index.get(&(profile, url.to_string())) {
            let v = &mut self.visits[idx];
            v.count += 1;
            v.last_ms = now;
            return true;
        }
        let idx = self.visits.len();
        self.visits.push(Visit::new(profile, url, now));
        self.index.insert((profile, url.to_string()), idx);
        if self.visits.iter().filter(|v| v.profile == profile).count() > MAX_ENTRIES {
            if let Some(worst) = self
                .visits
                .iter()
                .enumerate()
                .filter(|(_, v)| v.profile == profile)
                .min_by(|(_, a), (_, b)| score(a, now).total_cmp(&score(b, now)))
                .map(|(i, _)| i)
            {
                let removed = self.visits.swap_remove(worst);
                self.index.remove(&(removed.profile, removed.url));
                if let Some(moved) = self.visits.get(worst) {
                    self.index.insert((moved.profile, moved.url.clone()), worst);
                }
            }
        }
        true
    }

    pub fn clear(&mut self, profile: Id) {
        self.visits.retain(|v| v.profile != profile);
        self.rebuild_index();
    }

    pub fn assign_unowned(&mut self, profile: Id) -> bool {
        let mut changed = false;
        for visit in &mut self.visits {
            if visit.profile == 0 {
                visit.profile = profile;
                changed = true;
            }
        }
        if changed {
            self.rebuild_index();
        }
        changed
    }

    pub fn keep_profiles(&mut self, profiles: &[Id]) -> bool {
        let before = self.visits.len();
        self.visits.retain(|v| profiles.contains(&v.profile));
        if self.visits.len() != before {
            self.rebuild_index();
            return true;
        }
        false
    }

    pub fn set_title(&mut self, profile: Id, url: &str, title: &str) -> bool {
        self.ensure_index();
        let Some(&idx) = self.index.get(&(profile, url.to_string())) else {
            return false;
        };
        let v = &mut self.visits[idx];
        if v.title == title {
            return false;
        }
        title.clone_into(&mut v.title);
        v.title_lower = title.to_lowercase();
        true
    }

    pub fn recent(&self, profile: Id, limit: usize) -> Vec<Match> {
        let mut visits: Vec<&Visit> = self.visits.iter().filter(|v| v.profile == profile).collect();
        visits.sort_by(|a, b| b.last_ms.cmp(&a.last_ms));
        visits
            .into_iter()
            .take(limit)
            .map(|v| Match { url: v.url.clone(), title: v.title.clone(), site_prefix: false })
            .collect()
    }

    pub fn suggest(&self, profile: Id, query: &str, limit: usize, now: u64) -> Vec<Match> {
        let query = query.trim().to_lowercase();
        let words: Vec<&str> = query.split_whitespace().collect();
        if words.is_empty() {
            return Vec::new();
        }
        let mut ranked: Vec<(f64, Match)> = self
            .visits
            .iter()
            .filter(|v| v.profile == profile)
            .filter_map(|v| {
                let address_owned;
                let address = if v.address_lower.is_empty() {
                    address_owned = strip_scheme(&v.url).to_lowercase();
                    address_owned.as_str()
                } else {
                    v.address_lower.as_str()
                };
                let title_owned;
                let title = if v.title_lower.is_empty() && !v.title.is_empty() {
                    title_owned = v.title.to_lowercase();
                    title_owned.as_str()
                } else {
                    v.title_lower.as_str()
                };
                if !words.iter().all(|w| address.contains(w) || title.contains(w)) {
                    return None;
                }
                let site_prefix = address.starts_with(&query);
                let bonus = if site_prefix { 1000.0 } else { 0.0 };
                Some((score(v, now) + bonus, Match { url: v.url.clone(), title: v.title.clone(), site_prefix }))
            })
            .collect();
        ranked.sort_by(|a, b| b.0.total_cmp(&a.0));
        ranked.into_iter().map(|(_, m)| m).take(limit).collect()
    }
}

#[expect(clippy::cast_precision_loss, reason = "an age in milliseconds is far below 2^52")]
fn score(v: &Visit, now: u64) -> f64 {
    let days = now.saturating_sub(v.last_ms) as f64 / DAY_MS;
    (1.0 + f64::from(v.count)).ln() * 10.0 / (1.0 + days / 14.0)
}

fn strip_scheme(url: &str) -> &str {
    let rest = url.split_once("://").map_or(url, |(_, r)| r);
    rest.strip_prefix("www.").unwrap_or(rest)
}
