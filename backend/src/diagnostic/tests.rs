use super::*;
use serde_json::json;

fn events(value: serde_json::Value) -> Vec<RawEvent> {
    serde_json::from_value(value).unwrap()
}

#[test]
fn blue_screen_merges_same_boot_evidence() {
    let input = events(json!([
        {"channel":"System","provider":"Microsoft-Windows-Kernel-Power","event_id":41,"record_id":1,"recorded_at":20,"boot_key":"boot-1"},
        {"channel":"System","provider":"EventLog","event_id":6008,"record_id":2,"recorded_at":21,"occurred_at":15,"boot_key":"boot-1"},
        {"channel":"System","provider":"Microsoft-Windows-WER-SystemErrorReporting","event_id":1001,"record_id":3,"recorded_at":22,"boot_key":"boot-1","fields":{"code":"0x7e"}}
    ]));
    let window = Window { start: 10, end: 50 };
    let analysis = analyze_events(input.clone(), window, &[window]);
    assert_eq!(analysis.incidents.len(), 1);
    assert_eq!(analysis.incidents[0].category, Category::BlueScreen);
    assert_eq!(analysis.incidents[0].evidence.len(), 3);
    assert_eq!(analysis.incidents[0].time, 15);
    let later = Window { start: 16, end: 50 };
    assert!(analyze_events(input, later, &[later]).incidents.is_empty());
}

#[test]
fn graphics_recurrence_and_timing_only_update() {
    let input = events(json!((0..59).map(|i| json!({
        "channel":"Application","provider":"Windows Error Reporting","event_id":1001,
        "record_id":i,"recorded_at":200000+i,"report_id":format!("report-{i}"),
        "fields":{"event_name":"LiveKernelEvent","code":"141"}
    })).collect::<Vec<_>>()));
    let window = Window { start: 100000, end: 300000 };
    let mut analysis = analyze_events(input, window, &[window]);
    let changes: Vec<Change> = serde_json::from_value(json!([
        {"kind":"update","time":27200,"title":"Windows update"}
    ])).unwrap();
    attach_changes(&mut analysis.findings, &analysis.incidents, &changes);
    assert_eq!(analysis.counts[&Category::GraphicsReset], 59);
    assert_eq!(analysis.buckets[0].counts[&Category::GraphicsReset], 59);
    assert_eq!(analysis.findings[0].changes[0].basis, "timing");
    assert_eq!(analysis.findings[0].changes[0].seconds_before, 172800);
}

#[test]
fn shared_report_id_merges_app_records() {
    let input = events(json!([
        {"channel":"Application","provider":"Application Error","event_id":1000,"record_id":1,"recorded_at":20,"report_id":"first","fields":{"app":"app.exe"}},
        {"channel":"Application","provider":"Windows Error Reporting","event_id":1001,"record_id":2,"recorded_at":21,"report_id":"first","fields":{"event_name":"APPCRASH","app":"app.exe"}},
        {"channel":"Application","provider":"Application Error","event_id":1000,"record_id":3,"recorded_at":22,"report_id":"second","fields":{"app":"app.exe"}}
    ]));
    let window = Window { start: 10, end: 50 };
    let analysis = analyze_events(input, window, &[window]);
    assert_eq!(analysis.counts[&Category::AppCrash], 2);
    assert_eq!(analysis.findings[0].count, 2);
}
