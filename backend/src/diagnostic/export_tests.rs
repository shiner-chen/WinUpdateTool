use super::*;
use std::io::Read;

#[test]
fn archive_contains_offline_report_and_structured_files() {
    let directory = std::env::temp_dir().join(format!("adlink-diagnostics-test-{}", Uuid::new_v4()));
    fs::create_dir(&directory).unwrap();
    let result = (|| {
        let snapshot = ScanSnapshot::fixture();
        assert!(matches!(export_snapshot(&snapshot, &directory, &["foreign".into()], |_| {}), Err(ExportError::InvalidDump)));
        let exported = export_snapshot(&snapshot, &directory, &[], |_| {}).unwrap();
        let mut zip = zip::ZipArchive::new(File::open(&exported.path).unwrap()).unwrap();
        let mut html = String::new();
        zip.by_name("report.html").unwrap().read_to_string(&mut html).unwrap();
        assert!(html.contains("故障诊断"));
        assert_eq!(zip.len(), 4);
        assert_eq!(escape_html("<>&\"'"), "&lt;&gt;&amp;&quot;&#39;");
        drop(zip);
        fs::remove_file(exported.path).unwrap();
    })();
    fs::remove_dir(&directory).unwrap();
    result
}
