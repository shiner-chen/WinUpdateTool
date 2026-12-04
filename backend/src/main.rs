#![cfg_attr(all(windows, feature = "desktop", not(debug_assertions)), windows_subsystem = "windows")]

fn main() -> anyhow::Result<()> {
    adlink_maintenance_tool::run()
}
