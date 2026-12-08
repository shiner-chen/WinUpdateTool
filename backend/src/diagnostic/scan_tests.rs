use super::*;
use std::sync::atomic::{AtomicUsize, Ordering};

#[tokio::test]
async fn concurrent_ranges_share_or_conflict() {
    let store = ScanStore::default();
    let calls = Arc::new(AtomicUsize::new(0));
    let count = calls.clone();
    let first = store.start(7, async move {
        count.fetch_add(1, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(40)).await;
        Ok(Arc::new(ScanSnapshot::fixture()))
    }).unwrap();
    let second = store.start(7, async { panic!("duplicate scan") }).unwrap();
    assert!(store.start(90, async { panic!("conflicting scan") }).is_err());
    let (a, b) = tokio::join!(receive_scan(first), receive_scan(second));
    assert_eq!(a.unwrap().id, b.unwrap().id);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn expired_or_evicted_snapshot_is_unavailable() {
    let store = ScanStore::default();
    let first = ScanSnapshot::fixture();
    let id = first.id.clone();
    store.remember(Arc::new(first), Instant::now() - Duration::from_secs(1801));
    assert!(store.get(&id).is_none());
    let first = ScanSnapshot::fixture();
    let id = first.id.clone();
    store.remember(Arc::new(first), Instant::now());
    for _ in 0..3 {
        store.remember(Arc::new(ScanSnapshot::fixture()), Instant::now());
    }
    assert!(store.get(&id).is_none());
}

#[test]
fn invalid_change_rows_do_not_discard_valid_changes() {
    let part = json!({
        "changes": [
            {"kind":"update","time":20,"title":"KB1234567"},
            {"kind":"update","time":21,"title":null},
            {"kind":"update","time":22,"title":"KB1234568"}
        ],
        "sources": [{"source":"update","status":"read","requested_window":{"start":10,"end":30}}]
    });
    let mut sources = records(&part, "sources").unwrap();
    let changes = collected_records::<Change>(&part, "changes", "update", "变更", &mut sources);

    assert_eq!(changes.iter().map(|row| row.time).collect::<Vec<_>>(), [20, 22]);
    assert_eq!(sources.len(), 1);
    assert_eq!(sources[0]["status"], "partial");
    assert_eq!(sources[0]["requested_window"]["start"], 10);
    assert!(sources[0]["detail"].as_str().unwrap().contains('1'));
}

#[test]
fn invalid_change_payload_is_reported_as_an_unreadable_source() {
    for invalid in [json!(null), json!("invalid"), json!([{"time":20}])] {
        let part = json!({"changes": invalid});
        let mut sources = Vec::new();
        assert!(collected_records::<Change>(&part, "changes", "driver", "变更", &mut sources).is_empty());
        assert_eq!(sources[0]["source"], "driver");
        assert_eq!(sources[0]["status"], "failed");
    }
}

#[test]
fn empty_changes_keep_the_original_source_status() {
    let part = json!({"changes":[],"sources":[{"source":"driver","status":"denied"}]});
    let mut sources = records(&part, "sources").unwrap();
    assert!(collected_records::<Change>(&part, "changes", "driver", "变更", &mut sources).is_empty());
    assert_eq!(sources, [part["sources"][0].clone()]);
}

#[test]
fn malformed_event_rows_preserve_usable_events_and_channel_coverage() {
    let part = json!({
        "events":[
            {"channel":"System","provider":"Microsoft-Windows-Kernel-Power","event_id":41,
             "record_id":100,"recorded_at":20,"fields":{"code":"0"}},
            {"channel":"System","provider":"Microsoft-Windows-Kernel-Power","event_id":41,
             "record_id":null,"recorded_at":21}
        ],
        "sources":[{"source":"System","status":"partial_history","retained_window":{"start":15,"end":30}}]
    });
    let mut sources = records(&part, "sources").unwrap();
    let events = collected_records::<RawEvent>(&part, "events", "System", "事件", &mut sources);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].record_id, 100);
    assert_eq!(sources[0]["status"], "partial");
    assert_eq!(sources[0]["retained_window"]["start"], 15);
}

#[test]
fn an_unreadable_event_channel_does_not_discard_the_other_channel() {
    let system = json!({"events":null,"sources":[{"source":"System","status":"read"}]});
    let application = json!({"events":[{
        "channel":"Application","provider":"Application Error","event_id":1000,
        "record_id":200,"recorded_at":22
    }]});
    let mut sources = records(&system, "sources").unwrap();
    let mut events = collected_records::<RawEvent>(&system, "events", "System", "事件", &mut sources);
    events.extend(collected_records(&application, "events", "Application", "事件", &mut sources));
    let window = Window { start: 10, end: 30 };
    let analysis = analyze_events(events, window, &[window]);
    assert_eq!(analysis.counts[&Category::AppCrash], 1);
    assert_eq!(sources[0]["status"], "failed");
}
