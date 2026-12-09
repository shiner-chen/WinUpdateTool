pub const UNSUPPORTED_HARDWARE: &str = "本软件不支持该硬件平台，请与Alink售后团队联系。";

pub fn check() -> anyhow::Result<()> {
    #[cfg(windows)]
    {
        use crate::services::script_executor::ScriptExecutor;
        use anyhow::Context;
        use std::time::Duration;

        let result = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .context("无法启动硬件平台检测")?
            .block_on(ScriptExecutor::for_installation().execute_with_logs(
                "common/hardware-platform.ps1",
                &[],
                Some(Duration::from_secs(10)),
                None,
                |_| {},
            ))?;
        if result.success {
            return Ok(());
        }
    }
    anyhow::bail!(UNSUPPORTED_HARDWARE)
}
