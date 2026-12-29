use adblock::lists::{FilterSet, ParseOptions};
use adblock::request::Request;
use adblock::Engine;
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};

pub const LISTS: [(&str, &str); 4] = [
    ("easylist.txt", "https://easylist.to/easylist/easylist.txt"),
    ("easyprivacy.txt", "https://easylist.to/easylist/easyprivacy.txt"),
    ("ublock-filters.txt", "https://ublockorigin.github.io/uAssets/filters/filters.txt"),
    ("ublock-privacy.txt", "https://ublockorigin.github.io/uAssets/filters/privacy.txt"),
];

pub const SCRIPTLETS: (&str, &str) =
    ("scriptlets.js", "https://raw.githubusercontent.com/gorhill/uBlock/1.48.8/assets/resources/scriptlets.js");

pub const USER_RULES: &str = "my-filters.txt";

const CACHE_FILE: &str = "engine.dat";
const NET_CACHE_SHARDS: usize = 16;
const NET_CACHE_SLOTS: usize = 256;
const COSMETIC_CACHE_MAX: usize = 256;

const PAGE_SCRIPT: &str = r"(function(){if(window.__mbgaAddCSS)return;var style=null,queue=[];
function add(c){if(!c)return;var r=document.documentElement;if(!r){queue.push(c);return;}
if(!style||!style.isConnected){style=document.createElement('style');r.appendChild(style);}
var sh=style.sheet;if(sh){var ls=c.split('\n');for(var i=0;i<ls.length;i++)if(ls[i])try{sh.insertRule(ls[i],sh.cssRules.length);}catch(e){}}
else style.appendChild(document.createTextNode(c+'\n'));}
window.__mbgaAddCSS=add;
if(!document.documentElement){new MutationObserver(function(_,o){if(document.documentElement){o.disconnect();queue.splice(0).forEach(add);}}).observe(document,{childList:true});}
add(__CSS__);
try{__SCRIPTLETS__}catch(e){}
__COLLECT__})();";

const COLLECTOR: &str = r"var seenC=new Set(),seenI=new Set(),attrNodes=new Set(),treeNodes=new Set(),timer=0,idle=0;
function scan(el,c,i){if(el.classList)for(var k of el.classList)if(!seenC.has(k)){seenC.add(k);c.push(k);}
if(el.id&&!seenI.has(el.id)){seenI.add(el.id);i.push(el.id);}}
function flush(){timer=0;idle=0;var c=[],i=[];
for(var n of attrNodes)if(n.isConnected)scan(n,c,i);
treeNodes.forEach(function(n){
if(!n.isConnected)return;
for(var p=n.parentElement;p;p=p.parentElement)if(treeNodes.has(p))return;
scan(n,c,i);for(var el of n.querySelectorAll('[class],[id]'))scan(el,c,i);});
attrNodes.clear();treeNodes.clear();
for(var s=0;s<c.length||s<i.length;s+=500)console.debug('__mbga_cosmetic:'+JSON.stringify({c:c.slice(s,s+500),i:i.slice(s,s+500)}));}
function later(){if(timer||idle)return;if(typeof requestIdleCallback==='function')idle=requestIdleCallback(flush,{timeout:500});else timer=setTimeout(flush,300);}
function start(){treeNodes.add(document.documentElement);later();
new MutationObserver(function(ms){for(var m of ms){
if(m.type==='attributes')attrNodes.add(m.target);
else for(var n of m.addedNodes)if(n.nodeType===1)treeNodes.add(n);}
if(attrNodes.size||treeNodes.size)later();
}).observe(document.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:['class','id']});}
if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',start);else start();";

#[derive(serde::Deserialize)]
struct Names {
    #[serde(default)]
    c: Vec<String>,
    #[serde(default)]
    i: Vec<String>,
}

#[derive(Clone, Copy, Default)]
struct NetSlot {
    h1: u64,
    h2: u64,
    blocked: bool,
    occupied: bool,
}

struct NetworkCache {
    shards: [Mutex<Vec<NetSlot>>; NET_CACHE_SHARDS],
}

impl Default for NetworkCache {
    fn default() -> Self {
        Self { shards: std::array::from_fn(|_| Mutex::new(vec![NetSlot::default(); NET_CACHE_SLOTS])) }
    }
}

impl NetworkCache {
    fn get(&self, h1: u64, h2: u64) -> Option<bool> {
        let shard = usize::try_from(h1 & (NET_CACHE_SHARDS as u64 - 1)).unwrap_or(0);
        let slot = usize::try_from((h1 >> 4) & (NET_CACHE_SLOTS as u64 - 1)).unwrap_or(0);
        let guard = self.shards[shard].lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let entry = guard[slot];
        (entry.occupied && entry.h1 == h1 && entry.h2 == h2).then_some(entry.blocked)
    }

    fn insert(&self, h1: u64, h2: u64, blocked: bool) {
        let shard = usize::try_from(h1 & (NET_CACHE_SHARDS as u64 - 1)).unwrap_or(0);
        let slot = usize::try_from((h1 >> 4) & (NET_CACHE_SLOTS as u64 - 1)).unwrap_or(0);
        let mut guard = self.shards[shard].lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        guard[slot] = NetSlot { h1, h2, blocked, occupied: true };
    }

    fn clear(&self) {
        for shard in &self.shards {
            let mut guard = shard.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            guard.fill(NetSlot::default());
        }
    }
}

struct CachedCosmetic {
    needs_early: bool,
    page_script: String,
    generichide: bool,
    exceptions: HashSet<String>,
}

#[derive(Default)]
struct CosmeticCache {
    entries: HashMap<String, Arc<CachedCosmetic>>,
    order: VecDeque<String>,
}

impl CosmeticCache {
    fn get(&self, key: &str) -> Option<Arc<CachedCosmetic>> {
        self.entries.get(key).cloned()
    }

    fn insert(&mut self, key: String, value: Arc<CachedCosmetic>) {
        if let Some(existing) = self.entries.get_mut(&key) {
            *existing = value;
            return;
        }
        if self.entries.len() >= COSMETIC_CACHE_MAX {
            while let Some(oldest) = self.order.pop_front() {
                if self.entries.remove(&oldest).is_some() {
                    break;
                }
            }
        }
        self.order.push_back(key.clone());
        self.entries.insert(key, value);
    }

    fn clear(&mut self) {
        self.entries.clear();
        self.order.clear();
    }
}

fn hash_pair(url: &str, source_url: &str, kind: &str, method: &str) -> (u64, u64) {
    const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    const FNV_PRIME: u64 = 0x0100_0000_01b3;
    const ALT_OFFSET: u64 = 0x9e37_79b9_7f4a_7c15;
    const ALT_PRIME: u64 = 0xbf58_476d_1ce4_e5b9;

    let mut h1 = FNV_OFFSET;
    let mut h2 = ALT_OFFSET;
    for part in [url, source_url, kind, method] {
        for &b in part.as_bytes() {
            h1 ^= u64::from(b);
            h1 = h1.wrapping_mul(FNV_PRIME);
            h2 = h2.rotate_left(5) ^ u64::from(b);
            h2 = h2.wrapping_mul(ALT_PRIME);
        }
        h1 ^= 0xff;
        h1 = h1.wrapping_mul(FNV_PRIME);
        h2 ^= 0xff;
        h2 = h2.wrapping_mul(ALT_PRIME);
    }
    (h1, h2)
}

fn cosmetic_key(page: &str) -> &str {
    page.split_once('#').map_or(page, |(base, _)| base)
}

#[derive(Default)]
pub struct Blocker {
    engine: Option<Engine>,
    enabled: AtomicBool,
    allowed_empty: AtomicBool,
    allowed: RwLock<HashSet<String>>,
    net_cache: NetworkCache,
    cosmetic_cache: Mutex<CosmeticCache>,
}

impl Blocker {
    pub fn new(enabled: bool, allowed: impl IntoIterator<Item = String>) -> Blocker {
        let allowed: HashSet<String> = allowed.into_iter().collect();
        let empty = allowed.is_empty();
        Blocker {
            engine: None,
            enabled: AtomicBool::new(enabled),
            allowed_empty: AtomicBool::new(empty),
            allowed: RwLock::new(allowed),
            net_cache: NetworkCache::default(),
            cosmetic_cache: Mutex::new(CosmeticCache::default()),
        }
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.load(Ordering::Relaxed)
    }

    pub fn set_enabled(&self, enabled: bool) {
        self.enabled.store(enabled, Ordering::Relaxed);
    }

    pub fn allowed_snapshot(&self) -> HashSet<String> {
        self.allowed.read().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }

    pub fn set_allowed(&self, sites: impl IntoIterator<Item = String>) {
        let next: HashSet<String> = sites.into_iter().collect();
        let empty = next.is_empty();
        *self.allowed.write().unwrap_or_else(std::sync::PoisonError::into_inner) = next;
        self.allowed_empty.store(empty, Ordering::Relaxed);
        self.clear_caches();
    }

    pub fn load(&mut self, dir: &Path) -> bool {
        self.load_from(dir, true)
    }

    pub fn load_cached(&mut self, dir: &Path) -> bool {
        self.load_from(dir, false)
    }

    fn load_from(&mut self, dir: &Path, compile: bool) -> bool {
        let lists: Vec<_> = LISTS
            .iter()
            .map(|(name, _)| *name)
            .chain([USER_RULES])
            .map(|name| dir.join(name))
            .filter(|p| p.exists())
            .collect();
        if lists.is_empty() {
            return false;
        }
        let cache = dir.join(CACHE_FILE);
        let modified = |p: &Path| fs::metadata(p).and_then(|m| m.modified()).ok();
        let cache_fresh = modified(&cache).is_some_and(|c| lists.iter().all(|l| modified(l).is_some_and(|m| m <= c)));
        if cache_fresh {
            if let Ok(bytes) = fs::read(&cache) {
                let mut engine = Engine::default();
                if engine.deserialize(&bytes).is_ok() {
                    use_scriptlets(&mut engine, dir);
                    self.engine = Some(engine);
                    self.clear_caches();
                    return true;
                }
            }
        }
        if !compile {
            return false;
        }
        let mut set = FilterSet::new(false);
        for list in &lists {
            if let Ok(text) = fs::read_to_string(list) {
                set.add_filter_list(text, ParseOptions::default());
            }
        }
        let mut engine = Engine::new_with_filter_set(set);
        let _ = fs::write(&cache, engine.serialize());
        use_scriptlets(&mut engine, dir);
        self.engine = Some(engine);
        self.clear_caches();
        true
    }

    pub fn clear_caches(&self) {
        self.net_cache.clear();
        self.cosmetic_cache.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clear();
    }

    pub fn from_rules(rules: &str) -> Blocker {
        let mut set = FilterSet::new(false);
        set.add_filter_list(rules.to_string(), ParseOptions::default());
        Blocker {
            engine: Some(Engine::new_with_filter_set(set)),
            enabled: AtomicBool::new(true),
            allowed_empty: AtomicBool::new(true),
            allowed: RwLock::new(HashSet::new()),
            net_cache: NetworkCache::default(),
            cosmetic_cache: Mutex::new(CosmeticCache::default()),
        }
    }

    fn active_for(&self, page: &str) -> Option<&Engine> {
        if !self.enabled.load(Ordering::Relaxed) {
            return None;
        }
        let engine = self.engine.as_ref()?;
        if !self.allowed_empty.load(Ordering::Relaxed) {
            let site = crate::model::site_of(page);
            if self.allowed.read().unwrap_or_else(std::sync::PoisonError::into_inner).contains(&site) {
                return None;
            }
        }
        Some(engine)
    }

    fn cosmetic_for(&self, engine: &Engine, page: &str) -> Arc<CachedCosmetic> {
        let key = cosmetic_key(page);
        if let Some(hit) = self.cosmetic_cache.lock().unwrap_or_else(std::sync::PoisonError::into_inner).get(key) {
            return hit;
        }
        let resources = engine.url_cosmetic_resources(key);
        let css = hiding_css(resources.hide_selectors.iter());
        let needs_early = !resources.injected_script.trim().is_empty();
        let page_script = PAGE_SCRIPT
            .replace("__CSS__", &serde_json::to_string(&css).unwrap_or_else(|_| "\"\"".into()))
            .replace("__SCRIPTLETS__", &resources.injected_script)
            .replace("__COLLECT__", if resources.generichide { "" } else { COLLECTOR });
        let entry = Arc::new(CachedCosmetic {
            needs_early,
            page_script,
            generichide: resources.generichide,
            exceptions: resources.exceptions,
        });
        self.cosmetic_cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(key.to_string(), Arc::clone(&entry));
        entry
    }

    pub fn should_block(&self, url: &str, source_url: &str, page_url: &str, kind: &str, method: &str) -> bool {
        let Some(engine) = self.active_for(page_url) else { return false };
        let (h1, h2) = hash_pair(url, source_url, kind, method);
        if let Some(cached) = self.net_cache.get(h1, h2) {
            return cached;
        }
        let blocked = match Request::new(url, source_url, kind, method) {
            Ok(request) => engine.check_network_request(&request).should_block(),
            Err(_) => false,
        };
        self.net_cache.insert(h1, h2, blocked);
        blocked
    }

    pub fn needs_early_script(&self, page: &str) -> bool {
        self.active_for(page).is_some_and(|e| self.cosmetic_for(e, page).needs_early)
    }

    pub fn page_script(&self, page: &str) -> String {
        let Some(engine) = self.active_for(page) else { return String::new() };
        self.cosmetic_for(engine, page).page_script.clone()
    }

    pub fn cosmetic_reply(&self, page: &str, report: &str) -> String {
        let Some(engine) = self.active_for(page) else { return String::new() };
        let Ok(names) = serde_json::from_str::<Names>(report) else { return String::new() };
        let cached = self.cosmetic_for(engine, page);
        if cached.generichide {
            return String::new();
        }
        let selectors = engine.hidden_class_id_selectors(&names.c, &names.i, &cached.exceptions);
        if selectors.is_empty() {
            return String::new();
        }
        let css = hiding_css(selectors.iter());
        format!("window.__mbgaAddCSS&&window.__mbgaAddCSS({});", serde_json::to_string(&css).unwrap_or_default())
    }
}

fn hiding_css<'a>(selectors: impl Iterator<Item = &'a String>) -> String {
    let mut selectors: Vec<&str> = selectors.map(String::as_str).collect();
    selectors.sort_unstable();
    selectors.iter().map(|s| format!("{s}{{display:none!important}}")).collect::<Vec<_>>().join("\n")
}

fn use_scriptlets(engine: &mut Engine, dir: &Path) {
    let path = dir.join(SCRIPTLETS.0);
    if !path.exists() {
        return;
    }
    #[allow(deprecated)]
    let resources =
        std::panic::catch_unwind(|| adblock::resources::resource_assembler::assemble_scriptlet_resources(&path));
    if let Ok(resources) = resources {
        engine.use_resources(resources);
    }
}
