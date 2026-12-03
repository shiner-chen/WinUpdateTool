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
