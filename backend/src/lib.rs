#[cfg(feature = "web")]
mod api;
#[cfg(all(windows, feature = "desktop"))]
mod desktop;
#[cfg(feature = "web")]
mod diagnostic;
#[cfg(all(windows, feature = "web"))]
mod patch_directory;
#[cfg(feature = "web")]
mod web;

#[cfg(feature = "web")]
pub use web::run;
#[cfg(all(windows, feature = "desktop"))]
use web::start_server;
#[cfg(feature = "web")]
use web::ListeningPort;

#[cfg(any(feature = "web", all(windows, feature = "cli")))]
mod models;
#[cfg(any(feature = "web", all(windows, feature = "cli")))]
mod services;

#[cfg(any(feature = "web", feature = "cli"))]
pub mod maintenance;
#[cfg(any(feature = "web", all(windows, feature = "cli")))]
pub mod hardware_platform;
