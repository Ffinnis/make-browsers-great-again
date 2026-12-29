use crate::model::{collect_tabs, Id, State};
use crate::{now_ms, BrowserCore};
use serde::{Deserialize, Serialize};

pub const MAX_SPLIT_PANES: usize = 3;
const MIN_SPLIT_RATIO: f32 = 0.15;

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Split {
    pub id: Id,
    pub space_id: Id,
    pub tabs: Vec<Id>,
    #[serde(default)]
    pub ratios: Vec<f32>,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct SplitInfo {
    pub id: u64,
    pub tabs: Vec<u64>,
    pub ratios: Vec<f32>,
}

#[expect(clippy::cast_precision_loss, reason = "split pane count is at most MAX_SPLIT_PANES")]
pub(crate) fn normalize_ratios(count: usize, raw: &[f32]) -> Vec<f32> {
    if count == 0 {
        return Vec::new();
    }
    if raw.len() != count || raw.iter().any(|r| !r.is_finite() || *r <= 0.0) {
        let share = 1.0 / (count as f32);
        return vec![share; count];
    }
    let clamped: Vec<f32> = raw.iter().map(|r| r.max(MIN_SPLIT_RATIO)).collect();
    let total: f32 = clamped.iter().sum();
    if total <= 0.0 || !total.is_finite() {
        let share = 1.0 / (count as f32);
        return vec![share; count];
    }
    clamped.into_iter().map(|r| r / total).collect()
}

impl State {
    pub fn space_holds_tab(&self, space_id: Id, tab_id: Id) -> bool {
        let Some(space) = self.space(space_id) else {
            return false;
        };
        if !self.tabs.contains_key(&tab_id) {
            return false;
        }
        if space.today.contains(&tab_id) {
            return true;
        }
        if self.favorites.get(&space.profile_id).is_some_and(|favs| favs.contains(&tab_id)) {
            return true;
        }
        let mut pinned = Vec::new();
        collect_tabs(&space.pinned, &mut pinned);
        pinned.contains(&tab_id)
    }

    pub fn split_for_tab(&self, space_id: Id, tab_id: Id) -> Option<&Split> {
        self.splits.iter().find(|s| s.space_id == space_id && s.tabs.contains(&tab_id))
    }

    pub fn visible_tabs_in(&self, space_id: Id) -> Vec<Id> {
        let Some(active) = self.space(space_id).and_then(|s| s.active_tab) else {
            return Vec::new();
        };
        if let Some(split) = self.split_for_tab(space_id, active) {
            return split.tabs.clone();
        }
        vec![active]
    }

    pub fn visible_tabs(&self) -> Vec<Id> {
        self.visible_tabs_in(self.active_space)
    }

    pub fn split_neighbor(&self, space_id: Id, tab_id: Id) -> Option<Id> {
        let split = self.split_for_tab(space_id, tab_id)?;
        let index = split.tabs.iter().position(|t| *t == tab_id)?;
        if index + 1 < split.tabs.len() {
            Some(split.tabs[index + 1])
        } else if index > 0 {
            Some(split.tabs[index - 1])
        } else {
            None
        }
    }

    pub fn split_tabs(
        &mut self,
        space_id: Id,
        anchor_id: Id,
        incoming_id: Id,
        insert_index: Option<usize>,
        now: u64,
    ) -> Option<Id> {
        if anchor_id == incoming_id
            || !self.space_holds_tab(space_id, anchor_id)
            || !self.space_holds_tab(space_id, incoming_id)
        {
            return None;
        }

        if let Some(pos) = self.splits.iter().position(|s| s.space_id == space_id && s.tabs.contains(&anchor_id)) {
            if let Some(existing) = self.splits[pos].tabs.iter().position(|t| *t == incoming_id) {
                let target = insert_index.unwrap_or(self.splits[pos].tabs.len() - 1);
                let id = self.splits[pos].tabs.remove(existing);
                let index = target.min(self.splits[pos].tabs.len());
                self.splits[pos].tabs.insert(index, id);
                let split_id = self.splits[pos].id;
                self.activate_tab(space_id, incoming_id, now);
                return Some(split_id);
            }
            if self.splits[pos].tabs.len() >= MAX_SPLIT_PANES {
                return None;
            }
            let split_id = self.splits[pos].id;
            self.unsplit_tab(space_id, incoming_id, now);
            let pos = self.splits.iter().position(|s| s.id == split_id)?;
            let len = self.splits[pos].tabs.len();
            let index = insert_index.unwrap_or(len).min(len);
            self.splits[pos].tabs.insert(index, incoming_id);
            self.splits[pos].ratios = normalize_ratios(self.splits[pos].tabs.len(), &[]);
            self.activate_tab(space_id, incoming_id, now);
            return Some(split_id);
        }

        self.unsplit_tab(space_id, incoming_id, now);
        let tabs = if insert_index == Some(0) { vec![incoming_id, anchor_id] } else { vec![anchor_id, incoming_id] };
        let id = self.alloc();
        self.splits.push(Split { id, space_id, tabs, ratios: vec![0.5, 0.5] });
        self.activate_tab(space_id, incoming_id, now);
        Some(id)
    }

    pub fn open_split_tab(
        &mut self,
        space_id: Id,
        anchor_id: Id,
        url: &str,
        insert_index: Option<usize>,
        now: u64,
    ) -> Option<Id> {
        if !self.space_holds_tab(space_id, anchor_id) {
            return None;
        }
        if self.split_for_tab(space_id, anchor_id).is_some_and(|s| s.tabs.len() >= MAX_SPLIT_PANES) {
            return None;
        }
        let tab_id = self.open_tab(space_id, url, false, now)?;
        self.split_tabs(space_id, anchor_id, tab_id, insert_index, now)?;
        Some(tab_id)
    }

    pub fn unsplit_tab(&mut self, space_id: Id, tab_id: Id, now: u64) -> bool {
        let Some(pos) = self.splits.iter().position(|s| s.space_id == space_id && s.tabs.contains(&tab_id)) else {
            return false;
        };
        let visible = self.visible_tabs_in(space_id).contains(&tab_id);
        let Some(index) = self.splits[pos].tabs.iter().position(|t| *t == tab_id) else {
            return false;
        };
        if visible {
            self.note_use(tab_id, now);
        }
        self.splits[pos].tabs.remove(index);
        if index < self.splits[pos].ratios.len() {
            self.splits[pos].ratios.remove(index);
        }
        if self.splits[pos].tabs.len() < 2 {
            self.splits.remove(pos);
        } else {
            let count = self.splits[pos].tabs.len();
            self.splits[pos].ratios = normalize_ratios(count, &self.splits[pos].ratios);
        }
        true
    }

    pub fn unsplit_all_for_tab(&mut self, tab_id: Id, now: u64) {
        let spaces: Vec<Id> = self.splits.iter().filter(|s| s.tabs.contains(&tab_id)).map(|s| s.space_id).collect();
        for space_id in spaces {
            self.unsplit_tab(space_id, tab_id, now);
        }
    }

    pub fn swap_split_tabs(&mut self, space_id: Id, first: Id, second: Id) -> bool {
        if first == second {
            return false;
        }
        let Some(split) = self.splits.iter_mut().find(|s| s.space_id == space_id && s.tabs.contains(&first)) else {
            return false;
        };
        let (Some(a), Some(b)) =
            (split.tabs.iter().position(|t| *t == first), split.tabs.iter().position(|t| *t == second))
        else {
            return false;
        };
        split.tabs.swap(a, b);
        if split.ratios.len() == split.tabs.len() {
            split.ratios.swap(a, b);
        }
        true
    }

    pub fn set_split_ratios(&mut self, split_id: Id, ratios: &[f32]) {
        if let Some(split) = self.splits.iter_mut().find(|s| s.id == split_id) {
            split.ratios = normalize_ratios(split.tabs.len(), ratios);
        }
    }

    pub fn prune_splits(&mut self) {
        let mut kept = Vec::with_capacity(self.splits.len());
        let mut seen: Vec<(Id, Id)> = Vec::new();
        for mut split in std::mem::take(&mut self.splits) {
            if self.space(split.space_id).is_none() {
                continue;
            }
            let space_id = split.space_id;
            let mut next_tabs = Vec::with_capacity(split.tabs.len());
            let mut next_ratios = Vec::with_capacity(split.tabs.len());
            for (i, tab_id) in split.tabs.into_iter().enumerate() {
                if next_tabs.len() >= MAX_SPLIT_PANES {
                    break;
                }
                if self.space_holds_tab(space_id, tab_id) && !seen.contains(&(space_id, tab_id)) {
                    seen.push((space_id, tab_id));
                    next_tabs.push(tab_id);
                    if let Some(&r) = split.ratios.get(i) {
                        next_ratios.push(r);
                    }
                }
            }
            if next_tabs.len() >= 2 {
                split.ratios = normalize_ratios(next_tabs.len(), &next_ratios);
                split.tabs = next_tabs;
                kept.push(split);
            }
        }
        self.splits = kept;
    }

    pub fn space_splits(&self, space_id: Id) -> Vec<SplitInfo> {
        self.splits
            .iter()
            .filter(|s| s.space_id == space_id)
            .map(|s| SplitInfo { id: s.id, tabs: s.tabs.clone(), ratios: normalize_ratios(s.tabs.len(), &s.ratios) })
            .collect()
    }
}

#[uniffi::export]
impl BrowserCore {
    pub fn split_tabs(
        &self,
        space_id: u64,
        anchor_id: u64,
        incoming_id: u64,
        insert_index: Option<u32>,
    ) -> Option<u64> {
        self.mutate(|s, now| s.split_tabs(space_id, anchor_id, incoming_id, insert_index.map(|i| i as usize), now))
    }

    pub fn open_split_tab(&self, space_id: u64, anchor_id: u64, url: String, insert_index: Option<u32>) -> Option<u64> {
        let id =
            self.mutate(|s, now| s.open_split_tab(space_id, anchor_id, &url, insert_index.map(|i| i as usize), now))?;
        let mut inner = self.lock();
        if !inner.state.is_ephemeral_tab(id) {
            if let Some(profile) = inner.state.profile_of_tab(id) {
                if inner.history.record(profile, &url, now_ms()) {
                    inner.history_dirty = true;
                }
            }
        }
        Some(id)
    }

    pub fn unsplit_tab(&self, space_id: u64, tab_id: u64) -> bool {
        self.mutate(|s, now| s.unsplit_tab(space_id, tab_id, now))
    }

    pub fn swap_split_tabs(&self, space_id: u64, first: u64, second: u64) -> bool {
        self.mutate(|s, _| s.swap_split_tabs(space_id, first, second))
    }

    pub fn set_split_ratios(&self, split_id: u64, ratios: Vec<f32>) {
        self.mutate(|s, _| s.set_split_ratios(split_id, &ratios));
    }
}
