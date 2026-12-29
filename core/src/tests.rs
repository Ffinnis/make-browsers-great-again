use super::*;
use model::{resolve_input, Container, Pressure, State};

fn temp_dir(name: &str) -> String {
    let dir = std::env::temp_dir().join(format!("mbga-test-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    dir.to_string_lossy().into_owned()
}

fn home(s: &State) -> u64 {
    s.spaces[0].id
}

#[test]
fn default_state_has_one_space_and_profile() {
    let s = State::new_default();
    assert_eq!(s.spaces.len(), 1);
    assert_eq!(s.profiles.len(), 1);
    assert_eq!(s.active_space, home(&s));
}

#[test]
fn new_tabs_go_to_top_of_today_and_activate() {
    let mut s = State::new_default();
    let a = s.open_tab(home(&s), "https://a.com", true, 1).unwrap();
    let b = s.open_tab(home(&s), "https://b.com", true, 2).unwrap();
    assert_eq!(s.spaces[0].today, vec![b, a]);
    assert_eq!(s.visible_tab(), Some(b));
}

#[test]
fn closing_today_tab_selects_tab_below_then_above() {
    let mut s = State::new_default();
    let sp = home(&s);
    let a = s.open_tab(sp, "https://a.com", false, 1).unwrap();
    let b = s.open_tab(sp, "https://b.com", false, 2).unwrap();
    let c = s.open_tab(sp, "https://c.com", false, 3).unwrap();
    s.activate_tab(sp, b, 4);
    assert_eq!(s.close_tab(b, 5), (true, Some(a)));
    assert_eq!(s.close_tab(a, 6), (true, Some(c)));
    assert!(!s.tabs.contains_key(&a));
}

#[test]
fn closing_pinned_tab_sleeps_and_resets_url() {
    let mut s = State::new_default();
    let sp = home(&s);
    let t = s.open_tab(sp, "https://mail.com", true, 1).unwrap();
    s.move_item(t, Container::Pinned { space_id: sp, folder_id: None }, 0).unwrap();
    s.set_live(t, true, 0);
    s.update_tab(t, Some("https://mail.com/inbox/123"), None);
    assert!(!s.close_tab(t, 2).0);
    let tab = &s.tabs[&t];
    assert_eq!(tab.url, "https://mail.com");
    assert!(!tab.live);
    assert!(s.spaces[0].active_tab.is_none());
}

#[test]
fn favorites_are_shared_by_spaces_with_the_same_profile() {
    let mut s = State::new_default();
    let p = s.profiles[0].id;
    let work_profile = s.create_profile("Work");
    let sp2 = s.create_space("Side", "✨", 0, p);
    let sp3 = s.create_space("Work", "💼", 0, work_profile);
    let t = s.open_tab(home(&s), "https://x.com", false, 1).unwrap();
    s.move_item(t, Container::Favorites { profile_id: p }, 0).unwrap();
    assert_eq!(s.profile_of_tab(t), Some(p));
    assert!(s.favorites[&p].contains(&t));
    assert_eq!(s.space(sp2).unwrap().profile_id, p);
    assert_ne!(s.space(sp3).unwrap().profile_id, p);
}

#[test]
fn moving_tab_to_other_profile_requires_reload() {
    let mut s = State::new_default();
    let work = s.create_profile("Work");
    let sp2 = s.create_space("Work", "💼", 0, work);
    let t = s.open_tab(home(&s), "https://x.com", true, 1).unwrap();
    s.set_live(t, true, 0);
    let reload = s.move_item(t, Container::Today { space_id: sp2 }, 0).unwrap();
    assert_eq!(reload, vec![t]);
    assert!(!s.tabs[&t].live);
    assert!(s.spaces[0].active_tab.is_none());
}

#[test]
fn folders_nest_and_cannot_contain_themselves() {
    let mut s = State::new_default();
    let sp = home(&s);
    let outer = s.create_folder(sp, "Outer", None).unwrap();
    let inner = s.create_folder(sp, "Inner", Some(outer)).unwrap();
    let t = s.open_tab(sp, "https://x.com", false, 1).unwrap();
    s.move_item(t, Container::Pinned { space_id: sp, folder_id: Some(inner) }, 0).unwrap();
    assert_eq!(s.locate(t), Some(Container::Pinned { space_id: sp, folder_id: Some(inner) }));
    assert!(s.move_item(outer, Container::Pinned { space_id: sp, folder_id: Some(inner) }, 0).is_none());
    assert!(s.move_item(outer, Container::Today { space_id: sp }, 0).is_none());
    assert_eq!(s.delete_folder(outer), vec![t]);
    assert!(s.tabs.is_empty());
}

#[test]
fn reorder_within_list_uses_pre_removal_index() {
    let mut s = State::new_default();
    let sp = home(&s);
    let a = s.open_tab(sp, "a", false, 1).unwrap();
    let b = s.open_tab(sp, "b", false, 2).unwrap();
    let c = s.open_tab(sp, "c", false, 3).unwrap();
    s.move_item(c, Container::Today { space_id: sp }, 3).unwrap();
    assert_eq!(s.spaces[0].today, vec![b, a, c]);
    s.move_item(a, Container::Today { space_id: sp }, 0).unwrap();
    assert_eq!(s.spaces[0].today, vec![a, b, c]);
}

#[test]
fn sleeps_idle_and_excess_tabs_but_never_visible_or_audible() {
    let mut s = State::new_default();
    let sp = home(&s);
    s.policy.max_live_tabs = 2;
    s.policy.sleep_after_secs = 60;
    let mut ids = Vec::new();
    for i in 0..5 {
        let id = s.open_tab(sp, &format!("https://{i}.com"), true, 1_000 + i).unwrap();
        s.set_live(id, true, 0);
        ids.push(id);
    }
    s.set_audible(ids[0], true, 0);
    let sleepers = s.collect_sleepers(2_000, Pressure::Normal);
    assert_eq!(sleepers, vec![ids[1], ids[2]]);
    let sleepers = s.collect_sleepers(1_000 + 61_000 + 10, Pressure::Normal);
    assert_eq!(sleepers, vec![ids[3]]);
    assert!(s.tabs[&ids[4]].live);
    assert!(s.tabs[&ids[0]].live);
}

#[test]
fn sleeping_can_be_turned_off_but_memory_pressure_still_sleeps() {
    let mut s = State::new_default();
    let sp = home(&s);
    s.policy.sleep_after_secs = 0;
    s.policy.max_live_tabs = 0;
    let mut ids = Vec::new();
    for i in 0..40 {
        let id = s.open_tab(sp, &format!("https://{i}.com"), true, i).unwrap();
        s.set_live(id, true, 0);
        ids.push(id);
    }
    assert!(s.collect_sleepers(u64::MAX / 2, Pressure::Normal).is_empty());
    assert!(s.collect_sleepers(100, Pressure::Warning).is_empty(), "recently used tabs stay awake under warning");
    let after_idle = model::LIMIT_MIN_IDLE_MS + 100;
    assert_eq!(s.collect_sleepers(after_idle, Pressure::Warning).len(), 39 - 12);
    assert!(
        s.collect_sleepers(after_idle + 1_000, Pressure::Warning).is_empty(),
        "warning settles before sleeping more"
    );
    assert_eq!(s.collect_sleepers(after_idle + model::LIMIT_SETTLE_MS, Pressure::Critical).len(), 12);
}

#[test]
fn critical_pressure_sleeps_everything_hidden() {
    let mut s = State::new_default();
    let sp = home(&s);
    let a = s.open_tab(sp, "a", true, 1).unwrap();
    let b = s.open_tab(sp, "b", true, 2).unwrap();
    s.set_live(a, true, 0);
    s.set_live(b, true, 0);
    assert_eq!(s.collect_sleepers(3, Pressure::Critical), vec![a]);
}

#[test]
fn switching_profile_of_space_sleeps_its_live_tabs() {
    let mut s = State::new_default();
    let sp = home(&s);
    let work = s.create_profile("Work");
    let a = s.open_tab(sp, "a", true, 1).unwrap();
    s.set_live(a, true, 0);
    assert_eq!(s.set_space_profile(sp, work), vec![a]);
    assert_eq!(s.profile_of_tab(a), Some(work));
    assert!(s.delete_profile(work).is_none());
}

#[test]
fn omnibox_input_resolution() {
    let t = "https://s.test/?q=%s";
    assert_eq!(resolve_input("example.com", t), "https://example.com");
    assert_eq!(resolve_input("example.com/a?b=c", t), "https://example.com/a?b=c");
    assert_eq!(resolve_input("localhost:3000", t), "http://localhost:3000");
    assert_eq!(resolve_input("192.168.1.1", t), "http://192.168.1.1");
    assert_eq!(resolve_input("http://x", t), "http://x");
    assert_eq!(resolve_input("about:blank", t), "about:blank");
    assert_eq!(resolve_input("rust lifetimes", t), "https://s.test/?q=rust+lifetimes");
    assert_eq!(resolve_input("c++", t), "https://s.test/?q=c%2B%2B");
    assert_eq!(resolve_input("file.txt", t), "https://file.txt");
    assert_eq!(resolve_input("version1.2", t), "https://s.test/?q=version1.2");
}

#[test]
fn a_slept_tab_keeps_its_history_and_scroll_position() {
    let dir = temp_dir("page-state");
    let core = BrowserCore::new(dir.clone());
    let sp = core.snapshot().active_space;
    let t = core.open_tab(sp, "https://c.example.com/".into(), true).unwrap();
    core.view_created(t);
    core.record_navigation(
        t,
        "https://c.example.com/".into(),
        vec!["https://a.example.com/".into(), "https://b.example.com/".into()],
        vec!["https://d.example.com/".into()],
    );
    core.set_page_report(t, 420.0, false);
    assert!(core.persist());
    drop(core);

    let core = BrowserCore::new(dir);
    core.view_created(t);
    assert_eq!(core.take_restored_scroll(t), Some(420.0));
    assert_eq!(core.take_restored_scroll(t), None);
    assert_eq!(core.restored_nav(t), RestoredNav { back: true, forward: true });
    core.record_navigation(t, "https://c.example.com/".into(), vec![], vec![]);
    assert_eq!(core.pop_restored_back(t, "https://c.example.com/".into()).as_deref(), Some("https://b.example.com/"));
    core.record_navigation(t, "https://b.example.com/".into(), vec![], vec![]);
    assert_eq!(core.pop_restored_forward(t).as_deref(), Some("https://c.example.com/"));
    core.record_navigation(t, "https://c.example.com/".into(), vec!["https://b.example.com/".into()], vec![]);
    assert_eq!(core.pop_restored_forward(t).as_deref(), Some("https://d.example.com/"));
}

#[test]
fn following_a_link_drops_the_restored_forward_pages() {
    let dir = temp_dir("page-forward");
    let core = BrowserCore::new(dir);
    let sp = core.snapshot().active_space;
    let t = core.open_tab(sp, "https://b.example.com/".into(), true).unwrap();
    core.view_created(t);
    core.record_navigation(t, "https://b.example.com/".into(), vec![], vec!["https://c.example.com/".into()]);
    core.view_created(t);
    core.record_navigation(t, "https://b.example.com/".into(), vec![], vec![]);
    assert!(core.restored_nav(t).forward);
    core.record_navigation(t, "https://new.example.com/".into(), vec!["https://b.example.com/".into()], vec![]);
    assert!(!core.restored_nav(t).forward);
}

#[test]
fn tabs_with_unsaved_form_input_are_not_put_to_sleep() {
    let dir = temp_dir("editing");
    let core = BrowserCore::new(dir);
    let sp = core.snapshot().active_space;
    let draft = core.open_tab(sp, "https://draft.example.com/".into(), false).unwrap();
    let idle = core.open_tab(sp, "https://idle.example.com/".into(), false).unwrap();
    core.open_tab(sp, "https://front.example.com/".into(), true).unwrap();
    for id in [draft, idle] {
        core.set_live(id, true);
    }
    core.set_page_report(draft, 0.0, true);
    let sleepers = core.collect_sleepers(MemoryPressure::Critical);
    assert!(sleepers.contains(&idle));
    assert!(!sleepers.contains(&draft));
}

#[test]
fn duplicating_a_tab_copies_its_history() {
    let dir = temp_dir("duplicate");
    let core = BrowserCore::new(dir);
    let sp = core.snapshot().active_space;
    let t = core.open_tab(sp, "https://b.example.com/".into(), true).unwrap();
    core.view_created(t);
    core.record_navigation(t, "https://b.example.com/".into(), vec!["https://a.example.com/".into()], vec![]);
    let copy = core.duplicate_tab(t, sp).unwrap();
    core.view_created(copy);
    assert_eq!(core.tab(copy).unwrap().url, "https://b.example.com/");
    assert_eq!(
        core.pop_restored_back(copy, "https://b.example.com/".into()).as_deref(),
        Some("https://a.example.com/")
    );
}

#[test]
fn muted_tabs_stay_muted_after_a_restart() {
    let dir = temp_dir("muted");
    let core = BrowserCore::new(dir.clone());
    let sp = core.snapshot().active_space;
    let t = core.open_tab(sp, "https://loud.example.com".into(), true).unwrap();
    assert!(!core.tab(t).unwrap().muted);
    core.set_muted(t, true);
    assert!(core.persist());
    drop(core);
    let core = BrowserCore::new(dir);
    assert!(core.tab(t).unwrap().muted);
}

#[test]
fn persists_and_reloads_through_ffi() {
    let dir = temp_dir("persist");
    let core = BrowserCore::new(dir.clone());
    let snap = core.snapshot();
    let sp = snap.active_space;
    let t = core.open_tab(sp, "https://keep.me".into(), true).unwrap();
    core.update_tab(t, None, Some("Keep".into()));
    let f = core.create_folder(sp, "Docs".into(), None).unwrap();
    core.move_item(t, DropTarget::Pinned { space_id: sp, folder_id: Some(f) }, 0).unwrap();
    core.set_live(t, true);
    assert!(core.persist());
    drop(core);

    let core = BrowserCore::new(dir.clone());
    let snap = core.snapshot();
    let space = &snap.spaces[0];
    assert_eq!(space.pinned.len(), 2);
    assert_eq!(space.pinned[0].folder_name.as_deref(), Some("Docs"));
    let row = &space.pinned[1];
    assert_eq!(row.depth, 1);
    assert_eq!(row.parent_id, Some(f));
    let tab = row.tab.as_ref().unwrap();
    assert_eq!(tab.title, "Keep");
    assert_eq!(tab.pinned_url.as_deref(), Some("https://keep.me"));
    assert!(!tab.live, "tabs always start asleep");
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn spaces_start_each_session_empty_and_remember_choices_during_the_session() {
    let dir = temp_dir("session-selections");
    let core = BrowserCore::new(dir.clone());
    let initial = core.snapshot();
    let first = initial.active_space;
    let second = core.create_space("Second".into(), "2".into(), 0, initial.profiles[0].id);
    let first_tab = core.open_tab(first, "https://first.example".into(), true).unwrap();
    let second_tab = core.open_tab(second, "https://second.example".into(), true).unwrap();
    core.set_active_space(second);
    assert_eq!(core.snapshot().spaces[0].active_tab, Some(first_tab));
    assert_eq!(core.snapshot().spaces[1].active_tab, Some(second_tab));
    assert!(core.persist());
    drop(core);

    let core = BrowserCore::new(dir.clone());
    let restored = core.snapshot();
    assert_eq!(restored.active_space, second);
    assert!(restored.spaces.iter().all(|space| space.active_tab.is_none()));
    assert_eq!(restored.spaces[0].today[0].id, first_tab);
    assert_eq!(restored.spaces[1].today[0].id, second_tab);
    core.set_active_space(first);
    assert!(core.snapshot().spaces[0].active_tab.is_none());
    core.activate_tab(first, first_tab);
    core.set_active_space(second);
    assert!(core.snapshot().spaces[1].active_tab.is_none());
    core.activate_tab(second, second_tab);
    core.set_active_space(first);
    assert_eq!(core.snapshot().spaces[0].active_tab, Some(first_tab));
    core.set_active_space(second);
    assert_eq!(core.snapshot().spaces[1].active_tab, Some(second_tab));
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn saved_selections_from_older_versions_do_not_select_tabs_on_launch() {
    let mut state = State::new_default();
    let first = home(&state);
    let second = state.create_space("Second", "2", 0, state.profiles[0].id);
    let first_tab = state.open_tab(first, "https://first.example", true, 1).unwrap();
    let second_tab = state.open_tab(second, "https://second.example", true, 2).unwrap();
    let mut saved = serde_json::to_value(&state).unwrap();
    saved["spaces"][0]["active_tab"] = serde_json::json!(first_tab);
    saved["spaces"][1]["active_tab"] = serde_json::json!(second_tab);
    let restored: State = serde_json::from_value(saved).unwrap();
    assert!(restored.spaces.iter().all(|space| space.active_tab.is_none()));
    assert_eq!(restored.spaces[0].today, vec![first_tab]);
    assert_eq!(restored.spaces[1].today, vec![second_tab]);
}

#[test]
fn corrupt_state_is_backed_up() {
    let dir = temp_dir("corrupt");
    fs::create_dir_all(&dir).unwrap();
    fs::write(Path::new(&dir).join(STATE_FILE), b"{not json").unwrap();
    let core = BrowserCore::new(dir.clone());
    assert_eq!(core.snapshot().spaces.len(), 1);
    let backups = fs::read_dir(&dir)
        .unwrap()
        .filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().contains("corrupt"))
        .count();
    assert_eq!(backups, 1);
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn profile_dirs_are_direct_children_of_engine_root() {
    let dir = temp_dir("profiles");
    let core = BrowserCore::new(dir.clone());
    let profile = core.snapshot().profiles[0].id;
    let path = PathBuf::from(core.profile_dir(profile));
    assert_eq!(path.parent().unwrap(), Path::new(&core.engine_root_dir()));
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn freezes_idle_hidden_tabs_unless_they_play_or_notify() {
    let mut s = State::new_default();
    let sp = home(&s);
    s.policy.freeze_after_secs = 60;
    let pinned = s.open_tab(sp, "https://dashboard.example", true, 0).unwrap();
    s.move_item(pinned, Container::Pinned { space_id: sp, folder_id: None }, 0).unwrap();
    let mail = s.open_tab(sp, "https://mail.example", true, 0).unwrap();
    s.move_item(mail, Container::Pinned { space_id: sp, folder_id: None }, 1).unwrap();
    let favorite = s.open_tab(sp, "https://feed.example", true, 0).unwrap();
    s.move_item(favorite, Container::Favorites { profile_id: s.profiles[0].id }, 0).unwrap();
    let old = s.open_tab(sp, "https://a.example", true, 1_000).unwrap();
    let audible = s.open_tab(sp, "https://music.example", true, 2_000).unwrap();
    let visible = s.open_tab(sp, "https://b.example", true, 3_000).unwrap();
    for id in [pinned, mail, favorite, old, audible, visible] {
        s.set_live(id, true, 0);
    }
    s.set_audible(audible, true, 0);
    s.set_notifies_or_calls(mail, true);
    assert!(s.collect_freezers(30_000).is_empty());
    assert_eq!(s.collect_freezers(70_000), vec![pinned, favorite, old]);
    assert!(s.collect_freezers(80_000).is_empty(), "already frozen");
    assert!(s.thaw(old));
    assert!(!s.thaw(old));
    s.collect_freezers(90_000);
    s.set_live(old, false, 0);
    s.set_live(old, true, 0);
    assert!(!s.tabs[&old].frozen);
    let _ = visible;
}

#[test]
fn agent_tabs_sleep_after_a_few_idle_minutes_even_when_playing() {
    let mut s = State::new_default();
    let agents = s.create_space("Agents", "🤖", 0, s.profiles[0].id);
    s.agent_space = Some(agents);
    let sp = home(&s);
    let stream = s.open_tab(agents, "https://video.example/live", false, 0).unwrap();
    let busy = s.open_tab(agents, "https://dash.example", false, 0).unwrap();
    let kept = s.open_tab(agents, "https://kept.example", false, 0).unwrap();
    let site = s.open_tab(agents, "https://call.example/room", false, 0).unwrap();
    let draft = s.open_tab(agents, "https://form.example", false, 0).unwrap();
    let front = s.open_tab(agents, "https://front.example", true, 0).unwrap();
    let mine = s.open_tab(sp, "https://mine.example", false, 0).unwrap();
    s.open_tab(sp, "https://visible.example", true, 0).unwrap();
    for id in [stream, busy, kept, site, draft, front, mine] {
        s.set_live(id, true, 0);
    }
    s.set_audible(stream, true, 0);
    s.set_always_awake(kept, true);
    s.set_keep_awake("https://call.example/", true);
    s.tabs.get_mut(&draft).unwrap().page.editing = true;
    s.note_use(busy, 4 * 60 * 1000);
    let sleepers = s.collect_sleepers(model::AGENT_SLEEP_AFTER_MS + 1, Pressure::Normal);
    assert_eq!(sleepers, vec![stream, front]);
    assert!([busy, kept, site, draft, mine].iter().all(|id| s.tabs[id].live));
    assert_eq!(s.collect_sleepers(4 * 60 * 1000 + model::AGENT_SLEEP_AFTER_MS, Pressure::Normal), vec![busy]);
}

#[test]
fn over_the_memory_limit_sleeps_least_recently_used_tabs_first() {
    let mut s = State::new_default();
    let sp = home(&s);
    let other = s.create_space("Work", "💼", 0, s.profiles[0].id);
    let work_front = s.open_tab(other, "https://work.example", true, 0).unwrap();
    let oldest = s.open_tab(sp, "https://oldest.example", false, 10).unwrap();
    let playing = s.open_tab(sp, "https://music.example", false, 20).unwrap();
    let draft = s.open_tab(sp, "https://draft.example", false, 30).unwrap();
    let newer = s.open_tab(sp, "https://newer.example", false, 40).unwrap();
    let fresh = s.open_tab(sp, "https://fresh.example", false, model::LIMIT_MIN_IDLE_MS).unwrap();
    let visible = s.open_tab(sp, "https://visible.example", true, model::LIMIT_MIN_IDLE_MS + 10).unwrap();
    for id in [work_front, oldest, playing, draft, newer, fresh, visible] {
        s.set_live(id, true, 0);
    }
    s.set_audible(playing, true, 0);
    s.tabs.get_mut(&draft).unwrap().page.editing = true;
    s.policy.memory_limit_mb = 2000;
    let start = model::LIMIT_MIN_IDLE_MS + 100_000;
    assert!(s.collect_over_limit(2000, start).is_empty(), "at the limit");
    assert_eq!(s.collect_over_limit(2001, start), vec![oldest]);
    assert!(
        s.collect_over_limit(5000, start + model::LIMIT_SETTLE_MS - 1_000).is_empty(),
        "memory is still coming back"
    );
    assert_eq!(s.collect_over_limit(5000, start + model::LIMIT_SETTLE_MS), vec![newer, work_front]);
    assert!(s.tabs[&fresh].live, "recently used tab stays awake");
    assert!(s.collect_over_limit(5000, start + 2 * model::LIMIT_SETTLE_MS).is_empty());
    assert!(s.tabs[&visible].live && s.tabs[&playing].live && s.tabs[&draft].live);
    s.policy.memory_limit_mb = 0;
    s.set_live(oldest, true, 0);
    assert!(s.collect_over_limit(50_000, start + model::LIMIT_MIN_IDLE_MS + 200_000).is_empty(), "limit off");
    s.policy.memory_limit_mb = 2000;
    s.policy.max_live_tabs = 1;
    s.set_live(newer, true, 0);
    let after_sleep = start + model::LIMIT_MIN_IDLE_MS + 300_000;
    assert!(!s.collect_sleepers(after_sleep, Pressure::Normal).is_empty());
    assert!(s.collect_over_limit(50_000, after_sleep).is_empty(), "the sleep that just ran is still freeing memory");
    s.set_live(oldest, true, 0);
    let after_freeze = after_sleep + model::LIMIT_SETTLE_MS + 10_000;
    assert!(!s.collect_freezers(after_freeze).is_empty());
    assert!(s.collect_over_limit(50_000, after_freeze).is_empty(), "freezing just purged memory");
}

#[test]
fn old_state_files_get_default_policy_fields() {
    let json = r#"{"sleep_after_secs": 30, "max_live_tabs": 2}"#;
    let p: model::Policy = serde_json::from_str(json).unwrap();
    assert_eq!(p.sleep_after_secs, 30);
    assert_eq!(p.freeze_after_secs, model::Policy::default().freeze_after_secs);
    assert!(!p.strict_site_isolation);
    assert_eq!(p.memory_limit_mb, 4000);
}

#[test]
fn v1_states_upgrade_the_old_memory_limit_default_once() {
    let mut legacy = State::new_default();
    legacy.version = 1;
    legacy.policy.memory_limit_mb = 2500;
    legacy.upgrade_defaults();
    assert_eq!(legacy.version, model::STATE_VERSION);
    assert_eq!(legacy.policy.memory_limit_mb, 4000);

    let mut custom = State::new_default();
    custom.version = 1;
    custom.policy.memory_limit_mb = 2000;
    custom.upgrade_defaults();
    assert_eq!(custom.version, model::STATE_VERSION);
    assert_eq!(custom.policy.memory_limit_mb, 2000);

    let mut chosen_after = State::new_default();
    chosen_after.policy.memory_limit_mb = 2500;
    chosen_after.upgrade_defaults();
    assert_eq!(chosen_after.policy.memory_limit_mb, 2500);
}

#[test]
fn pausing_audio_closing_little_window_and_unsplitting_refresh_recency() {
    let mut s = State::new_default();
    let sp = home(&s);
    s.policy.sleep_after_secs = 60;
    let music = s.open_tab(sp, "https://music.example", false, 0).unwrap();
    let little = s.open_tab(sp, "https://little.example", false, 0).unwrap();
    let anchor = s.open_tab(sp, "https://anchor.example", true, 0).unwrap();
    let pane = s.open_tab(sp, "https://pane.example", false, 0).unwrap();
    s.split_tabs(sp, anchor, pane, None, 0).unwrap();
    s.activate_tab(sp, anchor, 0);
    for id in [music, little, anchor, pane] {
        s.set_live(id, true, 0);
    }
    s.set_audible(music, true, 0);
    s.set_shown_elsewhere(little, true, 0);

    let later = 10 * 60 * 1000;
    s.set_audible(music, false, later);
    s.set_shown_elsewhere(little, false, later);
    assert!(s.unsplit_tab(sp, pane, later));

    assert!(s.collect_sleepers(later + 30_000, Pressure::Normal).is_empty());
    assert!(s.collect_over_limit(50_000, later + 30_000).is_empty());
}

#[test]
fn states_with_the_first_sleep_defaults_get_the_current_ones() {
    let json = r#"{"sleep_after_secs": 600, "max_live_tabs": 8, "freeze_after_secs": 60, "archive_after_hours": 12}"#;
    let mut p: model::Policy = serde_json::from_str(json).unwrap();
    p.upgrade_first_defaults();
    let current = model::Policy::default();
    assert_eq!(
        (p.sleep_after_secs, p.max_live_tabs, p.freeze_after_secs),
        (current.sleep_after_secs, current.max_live_tabs, current.freeze_after_secs)
    );
    assert_eq!(p.archive_after_hours, 12, "other choices are kept");
    let mut chosen: model::Policy = serde_json::from_str(r#"{"sleep_after_secs": 900, "max_live_tabs": 8}"#).unwrap();
    chosen.upgrade_first_defaults();
    assert_eq!(chosen.sleep_after_secs, 900);
}

#[test]
fn each_spaces_current_tab_and_freshly_loaded_tabs_stay_awake() {
    let mut s = State::new_default();
    let home = home(&s);
    let front = s.open_tab(home, "https://front.com", true, 0).unwrap();
    s.set_live(front, true, 0);
    let other = s.create_space("Other", "", 0, s.spaces[0].profile_id);
    let shown = s.open_tab(other, "https://shown.com", true, 0).unwrap();
    s.set_live(shown, true, 0);
    s.set_active_space(other, 0);
    let hour = 3_600_000;
    let later = 10 * hour;
    assert!(s.collect_sleepers(later, model::Pressure::Normal).is_empty());
    let warmed = s.open_tab(home, "https://warmed.com", false, 0).unwrap();
    s.set_live(warmed, true, later);
    assert!(s.collect_sleepers(later + hour, model::Pressure::Normal).is_empty());
    assert_eq!(s.collect_sleepers(later + 3 * hour, model::Pressure::Normal), vec![warmed]);
    assert_eq!(s.collect_sleepers(later + 3 * hour, model::Pressure::Critical), vec![front]);
}

#[test]
fn engine_paths_are_resolved_through_symlinks() {
    let real = temp_dir("real");
    let link = temp_dir("link");
    fs::create_dir_all(&real).unwrap();
    let _ = fs::remove_file(&link);
    std::os::unix::fs::symlink(&real, &link).unwrap();
    let core = BrowserCore::new(link.clone());
    let root = PathBuf::from(core.engine_root_dir());
    assert_eq!(root, fs::canonicalize(&real).unwrap().join("engine"));
    let _ = fs::remove_file(&link);
    let _ = fs::remove_dir_all(real);
}

#[test]
fn only_new_state_needs_onboarding() {
    assert!(!State::new_default().onboarded);
    let mut v = serde_json::to_value(State::new_default()).unwrap();
    v.as_object_mut().unwrap().remove("onboarded");
    let old: State = serde_json::from_value(v).unwrap();
    assert!(old.onboarded);
}

#[test]
fn kept_awake_sites_never_sleep_or_freeze() {
    let mut s = State::new_default();
    let sp = home(&s);
    let mail = s.open_tab(sp, "https://Mail.example.com/inbox", false, 1).unwrap();
    let news = s.open_tab(sp, "https://news.example.com", false, 1).unwrap();
    let visible = s.open_tab(sp, "https://other.example.com", true, 1).unwrap();
    for id in [mail, news, visible] {
        s.set_live(id, true, 0);
    }
    s.set_keep_awake("https://www.mail.example.com/settings", true);
    assert!(s.keeps_awake("https://mail.example.com:443/x"));
    assert_eq!(s.collect_freezers(10_000_000), vec![news]);
    assert_eq!(s.collect_sleepers(10_000_000, Pressure::Critical), vec![news]);
    s.set_keep_awake("https://mail.example.com", false);
    assert!(s.keep_awake.is_empty());
}

#[test]
fn sites_kept_awake_in_settings_cover_their_subdomains() {
    let mut s = State::new_default();
    s.set_keep_awake_sites(&[
        " Slack.com ".into(),
        "https://www.mail.google.com/inbox".into(),
        String::new(),
        "slack.com".into(),
    ]);
    assert_eq!(s.keep_awake, vec!["slack.com", "mail.google.com"]);
    assert!(s.keeps_awake("https://app.slack.com/client"));
    assert!(s.keeps_awake("https://mail.google.com/"));
    assert!(!s.keeps_awake("https://notslack.com"));
    assert!(!s.keeps_awake("https://docs.google.com"));
    let sp = home(&s);
    let chat = s.open_tab(sp, "https://app.slack.com", false, 0).unwrap();
    let news = s.open_tab(sp, "https://news.example.com", false, 0).unwrap();
    s.open_tab(sp, "https://other.example.com", true, 0).unwrap();
    for id in [chat, news] {
        s.set_live(id, true, 0);
    }
    assert_eq!(s.collect_freezers(10_000_000), vec![news]);
    s.set_keep_awake("https://app.slack.com", false);
    assert_eq!(s.keep_awake, vec!["mail.google.com"]);
}

#[test]
fn tabs_kept_always_awake_never_sleep_freeze_or_archive() {
    let hour = 3_600_000;
    let mut s = State::new_default();
    let sp = home(&s);
    let kept = s.open_tab(sp, "https://news.example.com/a", false, 0).unwrap();
    let other = s.open_tab(sp, "https://news.example.com/b", false, 0).unwrap();
    let visible = s.open_tab(sp, "https://other.example.com", true, 0).unwrap();
    for id in [kept, other, visible] {
        s.set_live(id, true, 0);
    }
    s.set_always_awake(kept, true);
    assert_eq!(s.always_awake_tabs(), vec![kept]);
    assert_eq!(s.collect_freezers(30 * hour), vec![other]);
    assert_eq!(s.idle_today(sp, 24, 30 * hour), vec![other]);
    assert_eq!(s.collect_sleepers(30 * hour, Pressure::Critical), vec![other]);
    let saved: State = serde_json::from_str(&serde_json::to_string(&s).unwrap()).unwrap();
    assert!(saved.tabs[&kept].always_awake, "the choice is saved");
    s.set_always_awake(kept, false);
    assert_eq!(s.collect_sleepers(30 * hour, Pressure::Critical), vec![kept]);
}

#[test]
fn site_of_strips_www_port_and_user() {
    assert_eq!(model::site_of("https://user:pw@WWW.Example.com:8080/a?b"), "example.com");
    assert_eq!(model::site_of("about:blank"), "");
}

#[test]
fn history_ranks_sites_starting_with_the_query_first() {
    use history::History;
    let day = 86_400_000;
    let mut h = History::default();
    for _ in 0..30 {
        h.record(1, "https://news.example.com/github-trends", 10 * day);
    }
    h.record(1, "https://github.com/rust-lang/rust", 40 * day);
    h.record(1, "about:blank", 40 * day);
    h.set_title(1, "https://github.com/rust-lang/rust", "rust-lang/rust");
    let found = h.suggest(1, "git", 5, 40 * day);
    assert_eq!(found[0].url, "https://github.com/rust-lang/rust");
    assert!(found[0].site_prefix);
    assert_eq!(found.len(), 2);
    assert!(h.suggest(1, "rust lang", 5, 40 * day).iter().any(|m| m.title == "rust-lang/rust"));
    assert!(h.suggest(1, "blank", 5, 40 * day).is_empty());
}

#[test]
fn recent_history_lists_the_latest_visits_first() {
    use history::History;
    let mut h = History::default();
    h.record(1, "https://a.example.com/", 1);
    h.record(1, "https://b.example.com/", 2);
    h.record(1, "https://c.example.com/", 3);
    h.record(1, "https://a.example.com/", 4);
    let urls: Vec<String> = h.recent(1, 2).into_iter().map(|m| m.url).collect();
    assert_eq!(urls, ["https://a.example.com/", "https://c.example.com/"]);
}

#[test]
fn frequent_visits_last_month_beat_one_visit_today() {
    use history::History;
    let day = 86_400_000;
    let mut h = History::default();
    for i in 0..30 {
        h.record(1, "https://daily.example.com/", i * day);
    }
    h.record(1, "https://once.example.com/", 60 * day);
    let found = h.suggest(1, "example", 2, 60 * day);
    assert_eq!(found[0].url, "https://daily.example.com/");
}

#[test]
fn navigations_are_recorded_in_history_and_persisted() {
    let dir = temp_dir("history");
    let core = BrowserCore::new(dir.clone());
    let space = core.snapshot().spaces[0].id;
    let profile = core.snapshot().spaces[0].profile_id;
    let tab = core.open_tab(space, "https://a.example.com/".into(), true).unwrap();
    core.update_tab(tab, Some("https://b.example.com/page".into()), None);
    core.update_tab(tab, None, Some("Page B".into()));
    assert!(core.persist());
    let reopened = BrowserCore::new(dir.clone());
    let found = reopened.suggest_history(profile, "b.ex".into(), 5);
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].title, "Page B");
    assert_eq!(reopened.suggest_history(profile, "a.example".into(), 5).len(), 1);
    reopened.clear_history(profile);
    assert!(reopened.suggest_history(profile, "b.ex".into(), 5).is_empty());
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn history_and_closed_tabs_stay_isolated_per_profile_and_space() {
    let dir = temp_dir("history-profiles");
    let core = BrowserCore::new(dir.clone());
    let home_space = core.snapshot().spaces[0].id;
    let home_profile = core.snapshot().spaces[0].profile_id;
    let work_profile = core.create_profile("Work".into());
    let work_space = core.create_space("Work".into(), "💼".into(), 0, work_profile);

    let home_tab = core.open_tab(home_space, "https://personal.example/".into(), true).unwrap();
    let work_tab = core.open_tab(work_space, "https://work.atlassian.net/".into(), true).unwrap();
    core.update_tab(work_tab, None, Some("Jira".into()));

    assert!(core.suggest_history(home_profile, "atlassian".into(), 5).is_empty());
    assert_eq!(core.suggest_history(work_profile, "atlassian".into(), 5).len(), 1);
    assert!(core.suggest_history(work_profile, "personal".into(), 5).is_empty());
    assert_eq!(core.recent_history(home_profile, 5).len(), 1);
    assert_eq!(core.recent_history(work_profile, 5).len(), 1);

    core.close_tab(home_tab);
    core.close_tab(work_tab);
    assert_eq!(core.closed_tabs(10, home_space).iter().map(|t| t.id).collect::<Vec<_>>(), vec![home_tab]);
    assert_eq!(core.closed_tabs(10, work_space).iter().map(|t| t.id).collect::<Vec<_>>(), vec![work_tab]);

    core.clear_history(home_profile);
    assert!(core.recent_history(home_profile, 5).is_empty());
    assert_eq!(core.recent_history(work_profile, 5).len(), 1);

    core.delete_space(work_space);
    assert!(core.delete_profile(work_profile).is_some());
    assert!(core.recent_history(work_profile, 5).is_empty());
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn legacy_history_migrates_for_one_profile_and_drops_for_multiple() {
    let legacy = r#"{"visits":[{"url":"https://old.example/","title":"Old","count":2,"last_ms":10}]}"#;

    let single = temp_dir("history-legacy-single");
    let core = BrowserCore::new(single.clone());
    let profile = core.snapshot().spaces[0].profile_id;
    assert!(core.persist());
    fs::write(Path::new(&single).join(HISTORY_FILE), legacy).unwrap();
    let reopened = BrowserCore::new(single.clone());
    assert_eq!(reopened.suggest_history(profile, "old".into(), 5).len(), 1);
    let _ = fs::remove_dir_all(single);

    let multi = temp_dir("history-legacy-multi");
    let core = BrowserCore::new(multi.clone());
    let p1 = core.snapshot().spaces[0].profile_id;
    let p2 = core.create_profile("Work".into());
    core.create_space("Work".into(), "💼".into(), 0, p2);
    assert!(core.persist());
    fs::write(Path::new(&multi).join(HISTORY_FILE), legacy).unwrap();
    let reopened = BrowserCore::new(multi.clone());
    assert!(reopened.suggest_history(p1, "old".into(), 5).is_empty());
    assert!(reopened.suggest_history(p2, "old".into(), 5).is_empty());
    let _ = fs::remove_dir_all(multi);
}

#[test]
fn downloads_are_listed_newest_first_and_interrupted_ones_fail_after_a_restart() {
    use downloads::DownloadState;
    let dir = temp_dir("downloads");
    let core = BrowserCore::new(dir.clone());
    let first = core.start_download("https://a.example.com/a.zip".into(), "/tmp/a.zip".into(), false);
    let second = core.start_download("https://b.example.com/b.pdf".into(), String::new(), false);
    core.update_download(first, String::new(), 50, 0, DownloadState::Done);
    core.update_download(second, "/tmp/b.pdf".into(), 10, 100, DownloadState::Running);
    let listed = core.downloads(false);
    assert_eq!(listed.iter().map(|d| d.id).collect::<Vec<_>>(), vec![second, first]);
    assert_eq!((listed[1].received, listed[1].total, listed[1].path.as_str()), (50, 50, "/tmp/a.zip"));
    assert_eq!(listed[0].path, "/tmp/b.pdf");
    core.update_download(first, String::new(), 0, 0, DownloadState::Failed);
    assert_eq!(core.downloads(false)[1].state, DownloadState::Done);
    assert!(core.persist());

    let reopened = BrowserCore::new(dir.clone());
    let listed = reopened.downloads(false);
    assert_eq!(listed[0].state, DownloadState::Failed);
    assert_eq!(listed[1].state, DownloadState::Done);
    let third = reopened.start_download("https://c.example.com/c".into(), String::new(), false);
    assert!(third > second);
    reopened.clear_downloads(false);
    assert_eq!(reopened.downloads(false).iter().map(|d| d.id).collect::<Vec<_>>(), vec![third]);
    reopened.remove_download(third);
    assert_eq!(reopened.downloads(false).len(), 1);
    reopened.update_download(third, String::new(), 0, 0, DownloadState::Canceled);
    reopened.remove_download(third);
    assert!(reopened.downloads(false).is_empty());
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn old_finished_downloads_make_room_but_running_ones_stay() {
    use downloads::{DownloadState, Downloads};
    let mut list = Downloads::default();
    let running = list.start("https://a.example.com/big", "", false, 0);
    for n in 1..=150 {
        let id = list.start("https://a.example.com/small", "", false, n);
        list.update(id, "", 1, 1, DownloadState::Done);
    }
    assert_eq!(list.items().len(), 100);
    assert!(list.items().iter().any(|d| d.id == running));
    assert_eq!(list.items()[0].started_ms, 150);
    list.start("https://private.example/file", "", true, 151);
    assert_eq!(list.items().len(), 101);

    let mut busy = Downloads::default();
    let ids: Vec<u64> = (0..105).map(|n| busy.start("https://a.example.com/many", "", false, n)).collect();
    assert_eq!(busy.items().len(), 105);
    for id in ids {
        busy.update(id, "", 1, 1, DownloadState::Done);
    }
    assert_eq!(busy.items().len(), 100);
}

#[test]
fn closing_clearing_and_deleting_folders_can_be_undone() {
    let mut s = State::new_default();
    let sp = home(&s);
    let a = s.open_tab(sp, "https://a.com", false, 1).unwrap();
    let b = s.open_tab(sp, "https://b.com", false, 2).unwrap();
    let c = s.open_tab(sp, "https://c.com", false, 3).unwrap();
    s.close_tab(b, 4);
    assert_eq!(s.reopen_last(None), Some((sp, vec![b])));
    assert_eq!(s.spaces[0].today, vec![c, b, a]);

    s.clear_today(sp);
    assert!(s.spaces[0].today.is_empty());
    assert_eq!(s.closed_tabs(sp).map(|t| t.id).collect::<Vec<_>>(), vec![c, b, a]);
    assert_eq!(s.reopen_last(None), Some((sp, vec![c, b, a])));
    assert_eq!(s.spaces[0].today, vec![c, b, a]);
    assert!(!s.tabs[&a].live);

    let folder = s.create_folder(sp, "F", None).unwrap();
    s.move_item(a, Container::Pinned { space_id: sp, folder_id: Some(folder) }, 0);
    s.delete_folder(folder);
    assert!(!s.tabs.contains_key(&a));
    assert_eq!(s.reopen_last(None), Some((sp, vec![a])));
    assert_eq!(s.locate(a), Some(Container::Pinned { space_id: sp, folder_id: Some(folder) }));
    assert!(s.reopen_last(None).is_none());
}

#[test]
fn one_closed_tab_can_be_reopened_from_a_cleared_list() {
    let mut s = State::new_default();
    let sp = home(&s);
    let a = s.open_tab(sp, "https://a.com", false, 1).unwrap();
    let b = s.open_tab(sp, "https://b.com", false, 2).unwrap();
    s.clear_today(sp);
    assert_eq!(s.reopen_tab(a), Some(sp));
    assert_eq!(s.spaces[0].today, vec![a]);
    assert_eq!(s.closed_tabs(sp).map(|t| t.id).collect::<Vec<_>>(), vec![b]);
    assert_eq!(s.reopen_last(None), Some((sp, vec![b])));
    assert_eq!(s.spaces[0].today, vec![b, a]);
}

#[test]
fn only_so_many_closes_are_remembered() {
    let mut s = State::new_default();
    let sp = home(&s);
    for i in 0..(model::MAX_CLOSED as u64 + 5) {
        let t = s.open_tab(sp, "https://a.com", false, i).unwrap();
        s.close_tab(t, i);
    }
    assert_eq!(s.closed.len(), model::MAX_CLOSED);
}

#[test]
fn idle_drafts_are_only_archived_after_editing_ends() {
    let mut s = State::new_default();
    let sp = home(&s);
    let draft = s.open_tab(sp, "https://editor.example", false, 0).unwrap();
    s.open_tab(sp, "https://active.example", true, 0).unwrap();
    s.policy.archive_after_hours = 1;
    s.tabs.get_mut(&draft).unwrap().page.editing = true;
    assert!(s.archive_by_policy(3_600_000).is_empty());
    s.tabs.get_mut(&draft).unwrap().page.editing = false;
    assert_eq!(s.archive_by_policy(3_600_000), vec![draft]);
}

#[test]
fn idle_today_tabs_are_archived_by_policy_and_restorable() {
    let hour = 3_600_000;
    let mut s = State::new_default();
    let sp = home(&s);
    let old = s.open_tab(sp, "https://old.com", false, 0).unwrap();
    let kept = s.open_tab(sp, "https://mail.example.com", false, 0).unwrap();
    let fresh = s.open_tab(sp, "https://fresh.com", false, 30 * hour).unwrap();
    s.set_keep_awake("https://mail.example.com", true);
    assert_eq!(s.idle_today(sp, 24, 30 * hour), vec![old]);
    assert!(s.archive_by_policy(30 * hour).is_empty(), "off by default");
    s.policy.archive_after_hours = 24;
    assert_eq!(s.archive_by_policy(30 * hour), vec![old]);
    assert_eq!(s.spaces[0].today, vec![fresh, kept]);
    assert_eq!(s.reopen_last(None), Some((sp, vec![old])));
    assert_eq!(s.spaces[0].today, vec![fresh, kept, old]);
}

#[test]
fn blocker_cancels_matching_requests_except_on_allowed_sites() {
    let b = blocker::Blocker::from_rules(
        "||ads.example.net^\n||tracker.example.org^$third-party\nnews.example.com##.ad-slot\n",
    );
    let page = "https://news.example.com/story";
    assert!(b.should_block("https://ads.example.net/banner.js", page, page, "script", "GET"));
    assert!(b.should_block("https://ads.example.net/banner.js", page, page, "script", "GET"));
    assert!(b.should_block("https://tracker.example.org/p.gif", page, page, "image", "GET"));
    assert!(!b.should_block("https://cdn.example.com/app.js", page, page, "script", "GET"));
    assert!(b.page_script(page).contains(".ad-slot{display:none!important}"));
    assert!(b.page_script(page).contains(".ad-slot{display:none!important}"));
    b.set_allowed(["news.example.com".into()]);
    assert!(!b.should_block("https://ads.example.net/banner.js", page, page, "script", "GET"));
    assert!(b.page_script(page).is_empty());
    b.set_allowed([]);
    b.set_enabled(false);
    assert!(!b.should_block("https://ads.example.net/banner.js", page, page, "script", "GET"));
}

#[test]
fn blocker_matches_the_requesting_frame_and_method_but_allows_sites_by_page() {
    let b =
        blocker::Blocker::from_rules("||m.stripe.com^$domain=~stripe.network\n||tracker.example.org^$method=post\n");
    let page = "https://shop.example/";
    let frame = "https://m.stripe.network/inner.html";
    let stripe = "https://m.stripe.com/6";
    let tracker = "https://tracker.example.org/event";
    assert!(b.should_block(stripe, page, page, "xmlhttprequest", "POST"));
    assert!(!b.should_block(stripe, frame, page, "xmlhttprequest", "POST"));
    assert!(!b.should_block(tracker, frame, page, "xmlhttprequest", "GET"));
    assert!(b.should_block(tracker, frame, page, "xmlhttprequest", "POST"));
    b.set_allowed(["shop.example".into()]);
    assert!(!b.should_block(tracker, frame, page, "xmlhttprequest", "POST"));
}

#[test]
fn unchanged_page_report_does_not_mark_state_dirty_or_bump_revision() {
    let dir = temp_dir("page-report-dirty");
    let core = BrowserCore::new(dir.clone());
    let sp = core.snapshot().spaces[0].id;
    let tab = core.open_tab(sp, "https://example.com".into(), true).unwrap();
    assert!(core.persist());
    let rev = core.revision();
    core.set_page_report(tab, 0.0, false);
    assert_eq!(core.revision(), rev);
    assert!(!core.lock().dirty);
    core.set_page_report(tab, 240.0, true);
    assert_eq!(core.revision(), rev);
    assert!(core.lock().dirty);
    assert!(core.persist());
    core.set_page_report(tab, 240.4, true);
    assert!(!core.lock().dirty);
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn freezing_can_be_disabled_and_idle_today_respects_recent_use() {
    let hour = 3_600_000;
    let mut s = State::new_default();
    let sp = home(&s);
    s.policy.freeze_after_secs = 0;
    let tab = s.open_tab(sp, "https://example.com", false, 0).unwrap();
    s.open_tab(sp, "https://front.example.com", true, 0).unwrap();
    s.set_live(tab, true, 0);
    assert!(s.collect_freezers(30 * hour).is_empty());
    s.note_use(tab, 29 * hour);
    assert!(s.idle_today(sp, 24, 30 * hour).is_empty());
}

#[test]
fn blocker_compiles_lists_once_and_loads_the_cache() {
    let dir = PathBuf::from(temp_dir("filters"));
    fs::create_dir_all(&dir).unwrap();
    fs::write(dir.join(blocker::LISTS[0].0), "||ads.example.net^\n").unwrap();
    let mut first = blocker::Blocker::new(true, []);
    assert!(!first.load_cached(&dir), "nothing compiled yet");
    assert!(first.load(&dir));
    assert!(dir.join("engine.dat").exists());
    let mut cached = blocker::Blocker::new(true, []);
    assert!(cached.load_cached(&dir));
    let page = "https://a.com/";
    assert!(cached.should_block("https://ads.example.net/x.js", page, page, "script", "GET"));
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn video_conversion_is_on_until_turned_off() {
    let dir = temp_dir("convert-video");
    let core = BrowserCore::new(dir.clone());
    assert!(core.snapshot().convert_video);
    core.set_convert_video(false);
    assert!(core.persist());
    assert!(!BrowserCore::new(dir.clone()).snapshot().convert_video);
    let mut saved = serde_json::to_value(State::new_default()).unwrap();
    saved.as_object_mut().unwrap().remove("convert_video").unwrap();
    let state: State = serde_json::from_value(saved).unwrap();
    assert!(state.convert_video);
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn ad_settings_survive_a_restart() {
    let dir = temp_dir("ads");
    let core = BrowserCore::new(dir.clone());
    assert!(core.snapshot().block_ads);
    core.set_ads_allowed("https://www.example.com/a".into(), true);
    core.set_block_ads(false);
    assert!(core.persist());
    let reopened = BrowserCore::new(dir.clone());
    assert!(!reopened.snapshot().block_ads);
    fs::create_dir_all(reopened.filter_dir()).unwrap();
    fs::write(Path::new(&reopened.filter_dir()).join(blocker::LISTS[0].0), "||ads.example.net^\n").unwrap();
    assert!(!reopened.load_filters());
    reopened.set_block_ads(true);
    assert!(reopened.load_filters());
    let page = "https://b.com/";
    assert!(reopened.should_block(
        "https://ads.example.net/a.js".into(),
        page.into(),
        page.into(),
        "script".into(),
        "GET".into()
    ));
    let space = reopened.snapshot().spaces[0].id;
    let tab = reopened.open_tab(space, "https://example.com/b".into(), false).unwrap();
    assert!(reopened.tab(tab).unwrap().ads_allowed);
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn tabs_in_little_windows_stay_awake_and_the_main_window_moves_on() {
    let mut s = State::new_default();
    let sp = home(&s);
    let a = s.open_tab(sp, "https://a.com", false, 1).unwrap();
    let b = s.open_tab(sp, "https://b.com", true, 2).unwrap();
    for id in [a, b] {
        s.set_live(id, true, 0);
    }
    assert_eq!(s.step_away(b, 3), Some(a));
    assert_eq!(s.visible_tab(), Some(a));
    s.shown_elsewhere.push(b);
    assert!(s.collect_sleepers(10_000_000, Pressure::Critical).is_empty());
    assert!(s.collect_freezers(10_000_000).is_empty());
    assert_eq!(s.step_away(b, 4), None, "b is no longer the visible tab");
}

#[test]
fn generic_hiding_rules_follow_the_names_a_page_reports() {
    let b = blocker::Blocker::from_rules("##.generic-ad\n###top-banner\n@@||quiet.example^$generichide\n");
    let page = "https://news.example.com/";
    assert!(b.page_script(page).contains("__mbga_cosmetic"), "the collector runs");
    assert!(!b.page_script(page).contains("'\n'"));
    let reply = b.cosmetic_reply(page, r#"{"c":["generic-ad","story"],"i":["top-banner"]}"#);
    assert!(reply.contains(".generic-ad{display:none!important}"));
    assert!(reply.contains("#top-banner{display:none!important}"));
    assert!(b.cosmetic_reply(page, r#"{"c":["story"],"i":[]}"#).is_empty());
    assert!(b.cosmetic_reply(page, "not json").is_empty());
    assert!(!b.page_script("https://quiet.example/").contains("__mbga_cosmetic"));
    assert!(b.cosmetic_reply("https://quiet.example/", r#"{"c":["generic-ad"]}"#).is_empty());
}

#[test]
fn scriptlets_and_user_rules_come_from_the_filter_directory() {
    let dir = PathBuf::from(temp_dir("scriptlets"));
    fs::create_dir_all(&dir).unwrap();
    fs::write(
        dir.join(blocker::SCRIPTLETS.0),
        "/// set-constant.js\n/// alias set.js\n(function() {\nwindow['{{1}}'] = '{{2}}' === 'true';\n})();\n\n",
    )
    .unwrap();
    fs::write(dir.join(blocker::USER_RULES), "news.example.com##+js(set, mbgaFlag, true)\n||ads.example.net^\n")
        .unwrap();
    let mut b = blocker::Blocker::new(true, []);
    assert!(b.load(&dir), "user rules alone are enough");
    let script = b.page_script("https://news.example.com/");
    assert!(script.contains("mbgaFlag"), "{script}");
    let page = "https://news.example.com/";
    assert!(b.should_block("https://ads.example.net/a.js", page, page, "script", "GET"));
    assert!(!b.page_script("https://other.example.com/").contains("mbgaFlag"));
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn a_space_with_tabs_but_none_selected_gets_its_most_recent_tab() {
    let mut s = State::new_default();
    let sp = home(&s);
    let pinned = s.open_tab(sp, "https://pinned.com", false, 5).unwrap();
    s.move_item(pinned, Container::Pinned { space_id: sp, folder_id: None }, 0);
    let older = s.open_tab(sp, "https://older.com", false, 1).unwrap();
    let newer = s.open_tab(sp, "https://newer.com", false, 3).unwrap();
    let _ = (older, newer);
    s.spaces[0].active_tab = None;
    assert_eq!(s.select_default_tab(sp, 10), Some(pinned), "most recently used");
    assert_eq!(s.select_default_tab(sp, 11), None, "already has one");
    let mut t = State::new_default();
    let sp = home(&t);
    let first = t.open_tab(sp, "https://a.com", false, 1).unwrap();
    let second = t.open_tab(sp, "https://b.com", false, 1).unwrap();
    let _ = first;
    t.spaces[0].active_tab = None;
    assert_eq!(t.select_default_tab(sp, 2), Some(second));
    let mut e = State::new_default();
    let sp = home(&e);
    let fav = e.open_tab(sp, "https://fav.com", false, 1).unwrap();
    let profile = e.spaces[0].profile_id;
    e.move_item(fav, Container::Favorites { profile_id: profile }, 0);
    e.spaces[0].active_tab = None;
    assert_eq!(e.select_default_tab(sp, 2), None);
}

#[test]
fn passwords_stay_sealed_until_unlocked_with_the_right_key() {
    let dir = temp_dir("passwords");
    let core = BrowserCore::new(dir.clone());
    let profile = core.snapshot().profiles[0].id;
    assert_eq!(core.save_login(profile, "https://github.com/login".into(), "octocat".into(), "hunter2".into()), None);
    assert!(core.unlock_passwords(vec![7; 32]));
    let id = core.save_login(profile, "https://github.com/login".into(), "octocat".into(), "hunter2".into()).unwrap();
    assert!(core.persist());
    let raw = fs::read_to_string(Path::new(&dir).join("passwords.json")).unwrap();
    assert!(raw.contains("octocat") && !raw.contains("hunter2"));

    let core = BrowserCore::new(dir.clone());
    assert_eq!(core.saved_logins(profile)[0].site, "github.com");
    assert_eq!(core.login_password(id), None);
    assert!(!core.unlock_passwords(vec![8; 32]));
    assert!(core.unlock_passwords(vec![7; 32]));
    assert_eq!(core.login_password(id).as_deref(), Some("hunter2"));
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn logins_are_offered_on_their_site_and_saving_is_asked_once() {
    let dir = temp_dir("password-offers");
    let core = BrowserCore::new(dir.clone());
    let profile = core.snapshot().profiles[0].id;
    let other = core.create_profile("Work".into());
    core.unlock_passwords(vec![1; 32]);
    let page = || "https://accounts.example.co.uk/signin?next=/".to_string();
    assert_eq!(core.password_offer(profile, page(), "me".into(), "pw".into()), PasswordOffer::Save);
    let id = core.save_login(profile, page(), "me".into(), "pw".into()).unwrap();
    assert_eq!(core.password_offer(profile, page(), "me".into(), "pw".into()), PasswordOffer::Nothing);
    assert_eq!(core.password_offer(profile, page(), "me".into(), "new".into()), PasswordOffer::Update { login_id: id });
    assert_eq!(core.password_offer(profile, page(), "you".into(), "pw2".into()), PasswordOffer::Save);

    core.save_login(profile, "https://www.example.co.uk/".into(), "www".into(), "x".into());
    let names =
        |url: &str, p: u64| core.logins_for_page(p, url.into()).into_iter().map(|l| l.username).collect::<Vec<_>>();
    assert_eq!(names("https://accounts.example.co.uk/", profile), ["me", "www"]);
    assert_eq!(names("https://shop.example.co.uk/", profile).len(), 2);
    assert!(names("https://other.co.uk/", profile).is_empty());
    assert!(names("http://accounts.example.co.uk/", profile).is_empty());
    assert!(names("https://accounts.example.co.uk/", other).is_empty());

    core.never_save_passwords(profile, "https://ads.example/x".into());
    assert_eq!(
        core.password_offer(profile, "https://ads.example/".into(), "a".into(), "b".into()),
        PasswordOffer::Nothing
    );
    assert_eq!(core.never_saved_sites(profile), ["https://ads.example"]);
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn imported_passwords_merge_by_site_and_username() {
    use import::passwords::ImportedLogin;
    let dir = temp_dir("password-merge");
    let core = BrowserCore::new(dir.clone());
    let profile = core.snapshot().profiles[0].id;
    core.unlock_passwords(vec![3; 32]);
    let kept = core.save_login(profile, "https://a.example/".into(), "me".into(), "mine".into()).unwrap();
    let login = |url: &str, user: &str, pw: &str, changed: u64| ImportedLogin {
        url: url.into(),
        username: user.into(),
        password: pw.into(),
        created_ms: 1,
        used_ms: 0,
        changed_ms: changed,
    };
    let read = import::passwords::Read {
        logins: vec![
            login("https://a.example/login", "me", "older", 5),
            login("https://b.example/", "you", "b", 5),
            login("https://b.example/", "you", "b-newer", 9),
            login("ftp://c.example/", "x", "y", 5),
        ],
        never: vec!["https://ads.example/".into()],
        unreadable: 2,
    };
    let outcome = core.merge_logins(read, profile);
    assert_eq!((outcome.added, outcome.updated, outcome.kept, outcome.unreadable), (1, 1, 1, 2));
    assert_eq!(core.login_password(kept).as_deref(), Some("mine"));
    let b = core.logins_for_page(profile, "https://b.example/".into());
    assert_eq!(core.login_password(b[0].id).as_deref(), Some("b-newer"));
    assert_eq!(core.never_saved_sites(profile), ["https://ads.example"]);
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn private_spaces_are_left_out_of_the_saved_state_and_skip_history() {
    let dir = temp_dir("private-state");
    let core = BrowserCore::new(dir.clone());
    let home = core.snapshot().spaces[0].id;
    let home_profile = core.snapshot().spaces[0].profile_id;
    let normal = core.open_tab(home, "https://normal.example/".into(), true).unwrap();
    let private = core.open_private_space();
    let snapshot = core.snapshot();
    let space = snapshot.spaces.iter().find(|s| s.id == private).unwrap();
    assert!(space.ephemeral);
    assert_eq!(snapshot.profiles.len(), 1);
    assert!(core.profile_dir(space.profile_id).starts_with("private-"));
    core.set_active_space(private);
    let secret = core.open_tab(private, "https://secret.example/".into(), true).unwrap();
    core.update_tab(secret, Some("https://secret.example/next".into()), Some("Secret".into()));
    assert!(core.is_private_tab(secret));
    assert!(!core.is_private_tab(normal));
    assert!(core.suggest_history(home_profile, "secret".into(), 5).is_empty());
    assert!(core.suggest_history(space.profile_id, "secret".into(), 5).is_empty());
    assert!(core.suggest_history(space.profile_id, "normal".into(), 5).is_empty());
    assert_eq!(core.suggest_history(home_profile, "normal".into(), 5).len(), 1);
    assert!(core.persist());

    let saved = fs::read_to_string(Path::new(&dir).join(STATE_FILE)).unwrap();
    assert!(!saved.contains("secret.example"));
    assert!(!saved.contains("\"Private\""));
    let history = fs::read_to_string(Path::new(&dir).join(HISTORY_FILE)).unwrap();
    assert!(!history.contains("secret"));

    let reopened = BrowserCore::new(dir.clone());
    let snapshot = reopened.snapshot();
    assert_eq!(snapshot.spaces.len(), 1);
    assert_eq!(snapshot.active_space, home);
    assert!(reopened.tab(secret).is_none());
    assert!(reopened.tab(normal).is_some());
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn closing_a_private_space_discards_its_tabs_profile_and_closed_tabs() {
    let mut s = State::new_default();
    let home = home(&s);
    let private = s.open_private_space();
    let profile = s.space(private).unwrap().profile_id;
    let a = s.open_tab(private, "https://a.example/", true, 1).unwrap();
    let b = s.open_tab(private, "https://b.example/", true, 2).unwrap();
    s.close_tab(a, 3);
    assert!(s.move_item(b, Container::Favorites { profile_id: profile }, 0).is_some());
    let c = s.open_tab(private, "https://c.example/", true, 4).unwrap();
    s.set_active_space(private, 5);
    let mut closed = s.close_private_space(private).unwrap();
    closed.sort_unstable();
    assert_eq!(closed, vec![b, c]);
    assert!(s.tabs.is_empty());
    assert!(s.closed.is_empty());
    assert!(!s.has_ephemeral());
    assert!(!s.favorites.contains_key(&profile));
    assert_eq!(s.active_space, home);
    assert!(s.close_private_space(home).is_none());
}

#[test]
fn private_spaces_keep_to_themselves() {
    let mut s = State::new_default();
    let home = home(&s);
    let normal_profile = s.profiles[0].id;
    let private = s.open_private_space();
    let private_profile = s.space(private).unwrap().profile_id;
    let secret = s.open_tab(private, "https://secret.example/", true, 1).unwrap();
    let normal = s.open_tab(home, "https://normal.example/", true, 2).unwrap();
    assert!(s.move_item(secret, Container::Today { space_id: home }, 0).is_none());
    assert!(s.move_item(normal, Container::Favorites { profile_id: private_profile }, 0).is_none());
    assert!(s.set_space_profile(private, normal_profile).is_empty());
    assert_eq!(s.space(private).unwrap().profile_id, private_profile);
    assert!(s.set_space_profile(home, private_profile).is_empty());
    let other = s.create_space("Work", "💼", 0, private_profile);
    assert_eq!(s.space(other).unwrap().profile_id, normal_profile);
    assert!(s.delete_space(private).is_none());
    assert!(s.delete_space(other).is_some());
    assert!(s.delete_space(home).is_none());
    assert!(s.delete_profile(private_profile).is_none());
}

#[test]
fn private_windows_offer_no_password_saving_and_private_downloads_are_forgotten() {
    use downloads::DownloadState;
    let dir = temp_dir("private-extras");
    let core = BrowserCore::new(dir.clone());
    core.unlock_passwords(vec![3; 32]);
    let private = core.open_private_space();
    let profile = core.snapshot().spaces.iter().find(|s| s.id == private).unwrap().profile_id;
    let url = "https://a.example/login".to_string();
    assert_eq!(core.password_offer(profile, url.clone(), "me".into(), "pw".into()), PasswordOffer::Nothing);
    assert!(core.save_login(profile, url.clone(), "me".into(), "pw".into()).is_none());
    core.never_save_passwords(profile, url);
    assert!(core.never_saved_sites(profile).is_empty());

    let kept = core.start_download("https://a.example/a.zip".into(), "/tmp/a.zip".into(), false);
    let secret = core.start_download("https://secret.example/s.zip".into(), "/tmp/s.zip".into(), true);
    core.update_download(secret, String::new(), 5, 5, DownloadState::Done);
    assert_eq!(core.downloads(false).len(), 1);
    assert_eq!(core.downloads(true)[0].id, secret);
    core.clear_downloads(false);
    assert_eq!(core.downloads(true).len(), 1);
    core.update_download(kept, String::new(), 5, 5, DownloadState::Done);
    core.clear_downloads(true);
    assert!(core.downloads(true).is_empty());
    assert_eq!(core.downloads(false)[0].id, kept);
    let active = core.start_download("https://secret.example/active".into(), String::new(), true);
    let second = core.open_private_space();
    core.close_private_space(second);
    assert_eq!(core.downloads(true)[0].id, active);
    assert!(core.persist());
    let saved = fs::read_to_string(Path::new(&dir).join(DOWNLOADS_FILE)).unwrap();
    assert!(!saved.contains("secret.example"));
    core.close_private_space(private);
    assert!(core.downloads(true).is_empty());
    assert_eq!(core.downloads(false).iter().map(|d| d.id).collect::<Vec<_>>(), vec![kept]);
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn closed_private_tabs_reopen_only_in_their_window() {
    let mut s = State::new_default();
    let home = home(&s);
    let private = s.open_private_space();
    let normal = s.open_tab(home, "https://normal.example/", true, 1).unwrap();
    let secret = s.open_tab(private, "https://secret.example/", true, 2).unwrap();
    s.close_tab(normal, 3);
    s.close_tab(secret, 4);
    assert_eq!(s.closed_tabs(home).map(|t| t.id).collect::<Vec<_>>(), vec![normal]);
    assert_eq!(s.closed_tabs(private).map(|t| t.id).collect::<Vec<_>>(), vec![secret]);
    assert_eq!(s.reopen_last(None), Some((home, vec![normal])));
    assert!(s.reopen_last(None).is_none());
    assert_eq!(s.reopen_last(Some(private)), Some((private, vec![secret])));
}

#[test]
fn splits_hold_up_to_three_panes_and_stay_awake_together() {
    let mut state = State::new_default();
    let sp = home(&state);
    let first = state.open_tab(sp, "https://a.example/", true, 1).unwrap();
    let second = state.open_tab(sp, "https://b.example/", false, 2).unwrap();
    let third = state.open_tab(sp, "https://c.example/", false, 3).unwrap();
    let fourth = state.open_tab(sp, "https://d.example/", false, 4).unwrap();
    for id in [first, second, third, fourth] {
        state.set_live(id, true, 0);
    }

    let split_id = state.split_tabs(sp, first, second, Some(0), 10).unwrap();
    assert_eq!(state.visible_tabs(), vec![second, first]);
    assert_eq!(state.visible_tab(), Some(second));

    assert_eq!(state.split_tabs(sp, second, third, None, 11), Some(split_id));
    assert_eq!(state.visible_tabs(), vec![second, first, third]);
    assert_eq!(state.split_tabs(sp, first, fourth, None, 12), None);

    assert!(state.swap_split_tabs(sp, second, third));
    assert_eq!(state.visible_tabs(), vec![third, first, second]);

    state.set_split_ratios(split_id, &[0.5, 0.3, 0.2]);
    let ratios = &state.split_for_tab(sp, first).unwrap().ratios;
    assert!((ratios[0] - 0.5).abs() < 0.01 && (ratios[2] - 0.2).abs() < 0.01);

    let sleepers = state.collect_sleepers(10_000_000, Pressure::Critical);
    assert_eq!(sleepers, vec![fourth]);
    assert!(state.collect_freezers(10_000_000).is_empty());
    assert_eq!(state.idle_today(sp, 1, 10_000_000), vec![fourth]);

    let (removed, next) = state.close_tab(third, 20);
    assert!(removed);
    assert_eq!(next, Some(first));
    assert_eq!(state.visible_tabs(), vec![first, second]);

    assert!(state.unsplit_tab(sp, second, 22));
    assert!(state.split_for_tab(sp, first).is_none());
    assert_eq!(state.visible_tabs(), vec![first]);

    state.split_tabs(sp, first, second, None, 25).unwrap();
    assert_eq!(state.visible_tab(), Some(second));
    assert_eq!(state.step_away(first, 26), None);
    assert!(state.split_for_tab(sp, second).is_none());
    assert_eq!(state.visible_tabs(), vec![second]);
}

#[test]
fn splits_persist_and_detach_on_move_or_unload() {
    let dir = temp_dir("split-persist");
    let core = BrowserCore::new(dir.clone());
    let sp = core.snapshot().spaces[0].id;
    let profile = core.snapshot().spaces[0].profile_id;
    let other = core.create_space("Work".into(), "💼".into(), 0, profile);
    let a = core.open_tab(sp, "https://a.example/".into(), true).unwrap();
    let b = core.open_split_tab(sp, a, "https://b.example/".into(), None).unwrap();
    let split = core.snapshot().spaces[0].splits[0].clone();
    assert_eq!(split.tabs, vec![a, b]);
    core.set_split_ratios(split.id, vec![0.35, 0.65]);
    assert!(core.persist());

    let reopened = BrowserCore::new(dir.clone());
    let loaded = &reopened.snapshot().spaces[0].splits;
    assert_eq!(loaded.len(), 1);
    assert_eq!(loaded[0].tabs, vec![a, b]);
    assert!((loaded[0].ratios[0] - 0.35).abs() < 0.01);

    let _ = reopened.move_item(b, DropTarget::Today { space_id: other }, 0);
    assert!(reopened.snapshot().spaces[0].splits.is_empty());
    let _ = fs::remove_dir_all(dir);
}
