use serde::{Deserialize, Serialize};

/// 脚本的标准 JSON 输出结构
///
/// 所有 PowerShell 脚本必须输出这个格式：
/// ```json
/// {
///   "success": true,
///   "message": "USB 选择性挂起已禁用",
///   "data": { ... },
///   "timestamp": "2026-12-02T15:30:00"
/// }
/// ```
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ScriptResult {
    pub success: bool,
    #[serde(default)]
    pub message: String,
    #[serde(default)]
    pub data: serde_json::Value,
    #[serde(default)]
    pub timestamp: String,
    // 错误时脚本可能带 error_code
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
}

/// 统一 API 响应体
#[derive(Debug, Serialize)]
#[cfg(feature = "web")]
pub struct ApiResponse<T> {
    pub success: bool,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<T>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
}

#[cfg(feature = "web")]
impl<T> ApiResponse<T> {
    pub fn ok(message: impl Into<String>, data: T) -> Self {
        Self { success: true, message: message.into(), data: Some(data), error_code: None }
    }

    pub fn err(message: impl Into<String>) -> Self {
        Self { success: false, message: message.into(), data: None, error_code: None }
    }
}

#[cfg(feature = "web")]
impl ApiResponse<serde_json::Value> {
    pub fn script_failure(result: ScriptResult) -> Self {
        Self {
            success: false,
            message: result.message,
            data: Some(result.data),
            error_code: result.error_code,
        }
    }
}

/// Accept the original action request and the documented boolean form.
#[derive(Debug, Deserialize)]
#[cfg(feature = "web")]
pub struct PowerActionRequest {
    pub action: Option<String>,
    pub enabled: Option<bool>,
}

#[cfg(feature = "web")]
impl PowerActionRequest {
    pub fn resolve(self) -> Result<&'static str, &'static str> {
        match (self.action.as_deref(), self.enabled) {
            (Some(action), None) if action.eq_ignore_ascii_case("enable") => Ok("Enable"),
            (Some(action), None) if action.eq_ignore_ascii_case("disable") => Ok("Disable"),
            (None, Some(true)) => Ok("Enable"),
            (None, Some(false)) => Ok("Disable"),
            _ => Err("请提供 enable 或 disable 操作，或提供 enabled"),
        }
    }
}

#[derive(Debug, Deserialize)]
#[cfg(feature = "web")]
pub struct SleepRequest {
    pub action: Option<String>,
    pub sleep_enabled: Option<bool>,
    pub hibernate_enabled: Option<bool>,
}

#[cfg(feature = "web")]
impl SleepRequest {
    pub fn resolve(self) -> Result<&'static str, &'static str> {
        match (self.action, self.sleep_enabled, self.hibernate_enabled) {
            (action @ Some(_), None, None) => PowerActionRequest { action, enabled: None }.resolve(),
            (None, Some(sleep), Some(hibernate)) if sleep == hibernate => {
                PowerActionRequest { action: None, enabled: Some(sleep) }.resolve()
            }
            _ => Err("睡眠和休眠需要同时启用或禁用"),
        }
    }
}

/// 电源模式请求：{"mode": "high_performance" | "balanced" | "power_saver"}
#[derive(Debug, Deserialize)]
#[cfg(feature = "web")]
pub struct PowerModeRequest {
    pub mode: String,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn script_result_parse_full() {
        let json = r#"{
            "success": true,
            "message": "USB 选择性挂起已禁用",
            "data": {"registry_success": true, "devices_modified": 5},
            "timestamp": "2026-12-02T15:30:00"
        }"#;
        let r: ScriptResult = serde_json::from_str(json).unwrap();
        assert!(r.success);
        assert_eq!(r.message, "USB 选择性挂起已禁用");
        assert_eq!(r.data["devices_modified"], 5);
        assert!(r.error_code.is_none());
    }

    #[test]
    fn script_result_parse_error() {
        let json = r#"{
            "success": false,
            "message": "此脚本需要管理员权限",
            "error_code": "SCRIPT_ERROR"
        }"#;
        let r: ScriptResult = serde_json::from_str(json).unwrap();
        assert!(!r.success);
        assert_eq!(r.error_code.as_deref(), Some("SCRIPT_ERROR"));
    }

    #[test]
#[cfg(feature = "web")]
    fn power_action_request_parse() {
        let req: PowerActionRequest =
            serde_json::from_str(r#"{"action": "disable"}"#).unwrap();
        assert_eq!(req.resolve().unwrap(), "Disable");
    }

    #[test]
#[cfg(feature = "web")]
    fn power_mode_request_parse() {
        let req: PowerModeRequest =
            serde_json::from_str(r#"{"mode": "high_performance"}"#).unwrap();
        assert_eq!(req.mode, "high_performance");
    }
}
