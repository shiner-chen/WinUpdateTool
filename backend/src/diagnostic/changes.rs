use super::*;

pub fn attach_changes(findings: &mut [Finding], incidents: &[Incident], changes: &[Change]) {
    for finding in findings {
        let first = &incidents[finding.incident_ids[0] - 1];
        finding.changes = changes.iter().filter_map(|change| {
            let seconds_before = finding.first_seen - change.time;
            if !(1..=7 * 86400).contains(&seconds_before) {
                return None;
            }
            let component_match = first.evidence.iter().any(|event| {
                [("component_id", &change.component_id), ("inf", &change.inf)].into_iter().any(|(key, value)| {
                    value.as_ref().zip(event.fields.get(key)).is_some_and(|(left, right)| {
                        !left.is_empty() && left.eq_ignore_ascii_case(right)
                    })
                })
            });
            Some(RelatedChange {
                change: change.clone(),
                basis: if component_match { "component" } else { "timing" },
                seconds_before,
            })
        }).collect();
        finding.changes.sort_by_key(|entry| entry.seconds_before);
        finding.changes.truncate(12);
    }
}
