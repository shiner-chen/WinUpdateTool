use super::*;
use std::collections::BTreeSet;

fn classify(event: &RawEvent) -> Option<(Category, String)> {
    use Category::*;
    let value = |key| event.fields.get(key).map(String::as_str);
    let category = match (event.channel.as_str(), event.provider.as_str(), event.event_id) {
        ("System", "Microsoft-Windows-WER-SystemErrorReporting" | "BugCheck", 1001) => BlueScreen,
        ("System", "Microsoft-Windows-Kernel-Power", 41) if value("code").is_some_and(|code| code != "0" && code != "0x0") => BlueScreen,
        ("System", "Microsoft-Windows-Kernel-Power", 41) | ("System", "EventLog", 6008) => UnexpectedShutdown,
        ("System", "Display", 4101) => GraphicsReset,
        ("System", "Microsoft-Windows-WHEA-Logger", 17 | 18 | 19 | 20 | 46 | 47)
        | ("System", "Microsoft-Windows-Kernel-PnP", 219) => HardwareDriver,
        ("Application", "Application Error", 1000) | ("Application", "Application Hang", 1002) => AppCrash,
        ("Application", "Windows Error Reporting", 1001) => match value("event_name")? {
            "LiveKernelEvent" if matches!(value("code"), Some("117" | "141" | "0x117" | "0x141")) => GraphicsReset,
            "APPCRASH" | "BEX" | "BEX64" | "MoAppCrash" | "CLR20r3" => AppCrash,
            name if name.starts_with("AppHang") => AppCrash,
            _ => return None,
        },
        _ => return None,
    };
    let signature = match category {
        BlueScreen | GraphicsReset => value("code").map(|code| {
            if code.starts_with("0x") { code.to_owned() } else { format!("0x{code}") }
        }),
        AppCrash => value("app").map(str::to_ascii_lowercase),
        HardwareDriver => value("component_id").map(str::to_owned),
        UnexpectedShutdown => Some("上次关机异常".to_owned()),
    }.unwrap_or_else(|| format!("{} {}", event.provider, event.event_id));
    Some((category, signature))
}

pub fn analyze_events(mut events: Vec<RawEvent>, window: Window, boundaries: &[Window]) -> EventAnalysis {
    events.sort_by_key(|event| (event.recorded_at, event.record_id));
    let mut seen = BTreeSet::new();
    let mut groups = BTreeMap::<String, Vec<(Category, String, RawEvent)>>::new();
    for event in events {
        if !seen.insert((event.channel.clone(), event.record_id)) {
            continue;
        }
        let Some((category, signature)) = classify(&event) else { continue };
        let key = match category {
            Category::BlueScreen | Category::UnexpectedShutdown => event.boot_key.as_ref()
                .filter(|key| !key.is_empty()).map(|key| format!("boot:{key}")),
            Category::AppCrash | Category::GraphicsReset => event.report_id.as_ref()
                .filter(|key| !key.is_empty()).map(|key| format!("{category:?}:{key}")),
            _ => None,
        }.unwrap_or_else(|| format!("record:{}:{}", event.channel, event.record_id));
        groups.entry(key).or_default().push((category, signature, event));
    }

    let mut incidents = Vec::new();
    for group in groups.into_values() {
        let (category, signature, _) = group.iter()
            .min_by_key(|(category, _, event)| (*category, event.provider == "Microsoft-Windows-Kernel-Power"))
            .expect("event groups are nonempty");
        let occurred_at = group.iter().filter_map(|(_, _, event)| event.occurred_at).min();
        let time = occurred_at.unwrap_or(group[0].2.recorded_at);
        if window.contains(time) {
            incidents.push(Incident {
                id: 0,
                category: *category,
                time,
                time_basis: if occurred_at.is_some() { "occurred" } else { "recorded" },
                signature: signature.clone(),
                evidence: group.into_iter().map(|(_, _, event)| event).collect(),
            });
        }
    }
    incidents.sort_by_key(|incident| incident.time);

    let mut counts = Category::counts();
    let mut buckets: Vec<_> = boundaries.iter().map(|window| Bucket { window: *window, counts: Category::counts() }).collect();
    let mut findings = BTreeMap::new();
    for (index, incident) in incidents.iter_mut().enumerate() {
        incident.id = index + 1;
        *counts.entry(incident.category).or_default() += 1;
        if let Some(bucket) = buckets.iter_mut().find(|bucket| bucket.window.contains(incident.time)) {
            *bucket.counts.entry(incident.category).or_default() += 1;
        }
        let finding = findings.entry((incident.category, incident.signature.clone())).or_insert_with(|| Finding {
            category: incident.category,
            signature: incident.signature.clone(),
            first_seen: incident.time,
            last_seen: incident.time,
            count: 0,
            incident_ids: Vec::new(),
            changes: Vec::new(),
        });
        finding.last_seen = incident.time;
        finding.count += 1;
        finding.incident_ids.push(incident.id);
    }
    let mut findings: Vec<_> = findings.into_values().collect();
    findings.sort_by_key(|finding| (finding.category, std::cmp::Reverse(finding.count), std::cmp::Reverse(finding.last_seen)));
    EventAnalysis { counts, buckets, incidents, findings }
}
