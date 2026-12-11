use super::*;
use std::io::Read;

#[test]
fn archive_contains_offline_report_and_structured_files() {
    let directory = std::env::temp_dir().join(format!("adlink-diagnostics-test-{}", Uuid::new_v4()));
    fs::create_dir(&directory).unwrap();
    let result = (|| {
        let mut snapshot = ScanSnapshot::fixture();
        snapshot.overview = json!({
            "hardware": {"pci_devices": [{"Name":"Example <PCI>","PNPDeviceID":"PCI\\VEN_1234","ConfigManagerErrorCode":12}]},
            "drivers": [{"name":"Example <PCI>","version":"3.45.6","inf_name":"example.inf"}]
        });
        assert!(matches!(export_snapshot(&snapshot, &directory, &["foreign".into()], &[], |_| {}), Err(ExportError::InvalidDump)));
        let exported = export_snapshot(&snapshot, &directory, &[], &[], |_| {}).unwrap();
        let mut zip = zip::ZipArchive::new(File::open(&exported.path).unwrap()).unwrap();
        let mut html = String::new();
        zip.by_name("report.html").unwrap().read_to_string(&mut html).unwrap();
        assert!(html.contains("故障诊断"));
        assert!(html.contains("Example &lt;PCI&gt;"));
        assert!(html.contains("3.45.6"));
        assert!(html.contains("example.inf"));
        assert_eq!(zip.len(), 4);
        assert_eq!(escape_html("<>&\"'"), "&lt;&gt;&amp;&quot;&#39;");
        drop(zip);
        fs::remove_file(exported.path).unwrap();
    })();
    fs::remove_dir(&directory).unwrap();
    result
}

#[test]
fn event_log_failure_keeps_the_other_channel_and_report() {
    let directory = std::env::temp_dir().join(format!("adlink-diagnostics-test-{}", Uuid::new_v4()));
    fs::create_dir(&directory).unwrap();
    let snapshot = ScanSnapshot::fixture();
    let exported = export_snapshot_with(
        &snapshot, &directory, &[],
        &[EventLog::System, EventLog::Application, EventLog::System],
        |_| {},
        |channel, window, path| {
            assert_eq!(window.start, snapshot.window.start);
            assert_eq!(window.end, snapshot.window.end);
            fs::write(path, b"fixture event log")?;
            if channel == EventLog::System { anyhow::bail!("fixture access denied"); }
            Ok(())
        },
    ).unwrap();
    assert_eq!(fs::read_dir(&directory).unwrap().count(), 1);
    assert_eq!(exported.items.len(), 2);
    let mut zip = zip::ZipArchive::new(File::open(&exported.path).unwrap()).unwrap();
    assert!(zip.by_name("events/System.evtx").is_err());
    let mut application = String::new();
    zip.by_name("events/Application.evtx").unwrap().read_to_string(&mut application).unwrap();
    assert_eq!(application, "fixture event log");
    let mut html = String::new();
    zip.by_name("report.html").unwrap().read_to_string(&mut html).unwrap();
    assert!(html.contains("fixture access denied"));
    assert!(html.contains("events/Application.evtx"));
    drop(zip);
    fs::remove_file(exported.path).unwrap();
    fs::remove_dir(&directory).unwrap();
}
