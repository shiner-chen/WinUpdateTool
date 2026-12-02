# ADLINK 工控机维护工具 - API 设计文档

**版本**：v1.0  
**日期**：2026-12-01  
**后端服务地址**：`http://localhost:3000`

---

## 1. API 概览

### 1.1 设计原则
- **RESTful 风格**：使用标准 HTTP 方法（GET/POST/PUT/DELETE）
- **JSON 通信**：请求和响应均使用 JSON 格式
- **实时推送**：通过 WebSocket 推送日志和进度
- **无状态**：每个请求包含完整的上下文信息
- **错误一致性**：统一的错误响应格式

### 1.2 通信协议

| 协议 | 用途 | 端点 |
|------|------|------|
| HTTP REST | 命令和查询 | `http://localhost:3000/api/v1/*` |
| WebSocket | 实时日志和进度 | `ws://localhost:3000/ws` |

### 1.3 统一响应格式

**成功响应：**
```json
{
  "success": true,
  "data": { ... },
  "message": "操作成功"
}
```

**错误响应：**
```json
{
  "success": false,
  "error": {
    "code": "ERROR_CODE",
    "message": "错误描述",
    "details": "详细错误信息"
  }
}
```

---

## 2. 系统信息 API

### 2.1 获取系统状态
```http
GET /api/v1/system/status
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "product_model": "IMB-C47",
    "bios_version": "2.00.10",
    "os_version": "Windows 11 Pro 23H2",
    "cpu": "Intel Core i7-1265U",
    "memory": "16 GB DDR4",
    "driver_status": "up_to_date",
    "patch_status": "updates_available",
    "patch_count": 3,
    "power_mode": "high_performance",
    "usb_power_save": "disabled",
    "sleep_enabled": false
  }
}
```

### 2.2 获取系统详细信息
```http
GET /api/v1/system/info
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "hardware": {
      "product_model": "IMB-C47",
      "bios": {
        "vendor": "ADLINK TECHNOLOGY Inc.",
        "version": "2.00.10"
      },
      "cpu": {
        "name": "Intel Core i7-1265U",
        "cores": 10,
        "threads": 12
      },
      "memory": {
        "total_gb": 16,
        "type": "DDR4"
      },
      "storage": [
        {
          "name": "NVMe SSD",
          "size_gb": 512,
          "type": "NVMe"
        }
      ]
    },
    "software": {
      "os": {
        "name": "Windows 11 Pro",
        "version": "23H2",
        "build": "22631"
      }
    }
  }
}
```

---

## 3. 任务执行 API

### 3.1 执行优化计划
```http
POST /api/v1/tasks/execute
```

**请求体：**
```json
{
  "plan_name": "default",  // 或自定义计划名称
  "tasks": [
    "driver_update",
    "windows_update",
    "disable_usb_power_save",
    "disable_usb_redirect",
    "disable_sleep",
    "set_high_performance"
  ],
  "options": {
    "auto_reboot": false,
    "continue_on_error": true
  }
}
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "task_id": "task_20261201_103015_abc123",
    "status": "running",
    "total_steps": 6,
    "current_step": 0,
    "websocket_channel": "task_20261201_103015_abc123"
  }
}
```

### 3.2 查询任务状态
```http
GET /api/v1/tasks/{task_id}
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "task_id": "task_20261201_103015_abc123",
    "status": "running",  // running | completed | failed | cancelled
    "progress": {
      "total_steps": 6,
      "current_step": 3,
      "percent": 50,
      "current_task": "disable_usb_power_save",
      "current_task_name": "禁用 USB 节能"
    },
    "start_time": "2026-12-01T10:30:15Z",
    "end_time": null,
    "results": [
      {
        "task": "driver_update",
        "status": "completed",
        "message": "驱动更新完成"
      },
      {
        "task": "windows_update",
        "status": "completed",
        "message": "系统补丁安装完成"
      },
      {
        "task": "disable_usb_power_save",
        "status": "running",
        "message": "正在禁用 USB 节能..."
      }
    ]
  }
}
```

### 3.3 取消任务
```http
DELETE /api/v1/tasks/{task_id}
```

**响应示例：**
```json
{
  "success": true,
  "message": "任务已取消"
}
```

### 3.4 获取任务历史
```http
GET /api/v1/tasks/history?limit=10&offset=0
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "total": 25,
    "tasks": [
      {
        "task_id": "task_20261201_103015_abc123",
        "plan_name": "default",
        "status": "completed",
        "start_time": "2026-12-01T10:30:15Z",
        "end_time": "2026-12-01T10:35:20Z",
        "duration_seconds": 305
      }
    ]
  }
}
```

---

## 4. 驱动管理 API

### 4.1 查询驱动列表
```http
GET /api/v1/drivers/list
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "drivers": [
      {
        "name": "Audio v6.0.9079.1",
        "category": "Audio",
        "version": "6.0.9079.1",
        "size_mb": 303.89,
        "os_support": ["Windows 10", "Windows 11"],
        "status": "installed",
        "update_available": false
      },
      {
        "name": "Ethernet (i225-i226) v2.1.3.3",
        "category": "Network",
        "version": "2.1.3.3",
        "size_mb": 0.6,
        "os_support": ["Windows 11"],
        "status": "installed",
        "update_available": true,
        "new_version": "2.2.0.5"
      }
    ]
  }
}
```

### 查询 ADLINK 官网驱动目录

~~~http
GET /api/v1/drivers/catalog?model=IMB-C47&windows=Windows%2011
~~~

省略机型和系统时，应用尝试读取本机型号和 Windows 版本。找不到匹配机型时返回可选型号。响应的 data.packages 包含该型号和系统的官网包编号、版本、分类及大小，data.catalog_url 指向 ADLINK 官网。驱动包可在应用中登录后下载，也可打开官网操作。


### 下载单个官网驱动包

~~~http
POST /api/v1/drivers/download
~~~

~~~json
{"model":"IMB-C47","category":"Windows 11","package_id":11298,"credentials":{"email":"user@example.com","password":"example"}}
~~~

category 和 package_id 取自目录响应的 windows 和 id。directory 可指定 Windows 本地绝对路径，省略时使用 %LOCALAPPDATA%\ADLINK Maintenance Tool\Drivers。设置 Accept 为 application/x-ndjson 可接收进度日志和最终结果，成功响应包含文件路径和大小。


### 4.2 更新驱动

~~~http
POST /api/v1/drivers/update
~~~

开发版已支持从本机目录递归导入 INF 驱动，可使用驱动备份或已经解压的驱动目录。请求需要管理员权限。

~~~json
{"mode":"offline","directory":"D:\\DriverBackup"}
~~~

默认响应在操作完成后返回。设置请求头 Accept 为 application/x-ndjson 可接收实时日志和最终结果。最终结果的 data.drivers 包含每个驱动包的处理状态及 PnPUtil 退出码，data.reboot_required 表示是否需要手动重启。Windows 按设备匹配和驱动优先级选择驱动。

### 安装离线驱动包

~~~http
POST /api/v1/drivers/install-packages
~~~

~~~json
{"directory":"D:\\Drivers"}
~~~

省略 directory 或传 null 时使用默认下载目录。接口需要管理员权限，处理目录中的 ZIP、MSI 和 EXE。设置 Accept 为 application/x-ndjson 可接收实时日志，最终结果的 data.packages 包含逐包处理结果，data.reboot_required 表示是否需要重启。


### 4.3 备份驱动
```http
POST /api/v1/drivers/backup
```

**请求体：**
```json
{
  "backup_path": "D:\\DriverBackup"
}
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "task_id": "task_backup_20261201_103025"
  }
}
```

---

## 5. 补丁管理 API

### 5.1 查询可用补丁
```http
GET /api/v1/patches/available
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "patches": [
      {
        "kb_id": "KB5034441",
        "title": "2026-11 Cumulative Update for Windows 11",
        "size_mb": 523.5,
        "severity": "critical",
        "installed": false
      }
    ]
  }
}
```

### 5.2 安装补丁

```http
POST /api/v1/patches/install
```

在线安装支持 `patches` 中的 KB 编号或 `["all"]`。也可传入可用补丁列表返回的 `update_id`。网页按所选更新的唯一标识提交。

```json
{"mode":"online","update_ids":["eeb310b2-a667-47b2-b7e8-dc4ecd287c2d"]}
```

离线安装使用本机目录中的 MSU 和 CAB 文件。调用时提供 Windows 绝对路径，例如 `C:\WindowsPatches`。

```json
{"mode":"offline","directory":"C:\\WindowsPatches","patches":["all"]}
```

安装需要管理员权限。最终响应的 `data.patches` 包含各项处理结果。若 `data.reboot_required` 为真，请在合适的时间手动重启。API 的 `auto_reboot` 接受 `false`。

使用 `Accept: application/x-ndjson` 可以在安装请求上获取逐行日志及最终结果。客户端也可在发起安装前连接同源的 `/api/v1/patches/progress` WebSocket，接收当前安装的 `log` 和 `result` 事件。默认 HTTP 响应在安装完成后返回。


### 5.3 查询已安装补丁
```http
GET /api/v1/patches/installed
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "patches": [
      {
        "kb_id": "KB5034123",
        "title": "Security Update",
        "install_date": "2026-11-15"
      }
    ]
  }
}
```

---

## 6. 电源管理 API

### 6.1 获取电源模式
```http
GET /api/v1/power/mode
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "current_mode": "high_performance",
    "available_modes": [
      "high_performance",
      "balanced",
      "power_saver"
    ]
  }
}
```

### 6.2 设置电源模式
```http
PUT /api/v1/power/mode
```

**请求体：**
```json
{
  "mode": "high_performance"
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "电源模式已切换为高性能"
}
```

### 6.3 USB 节能管理
```http
PUT /api/v1/power/usb-selective-suspend
```

**请求体：**
```json
{
  "enabled": false
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "USB 节能已禁用"
}
```

### 6.4 睡眠/休眠管理
```http
PUT /api/v1/power/sleep
```

**请求体：**
```json
{
  "sleep_enabled": false,
  "hibernate_enabled": false
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "睡眠和休眠已禁用"
}
```

### 6.5 一键回滚电源设置
```http
POST /api/v1/power/rollback
```

**响应示例：**
```json
{
  "success": true,
  "message": "电源设置已回滚到默认状态"
}
```

---

## 7. 系统配置 API

### 7.1 防火墙管理
```http
PUT /api/v1/system/firewall
```

**请求体：**
```json
{
  "enabled": false
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "防火墙已关闭"
}
```

### 7.2 自动更新管理
```http
PUT /api/v1/system/auto-update
```

**请求体：**
```json
{
  "enabled": false
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "自动更新已关闭"
}
```

### 7.3 USB 重定向管理
```http
PUT /api/v1/system/usb-redirection
```

**请求体：**
```json
{
  "enabled": false
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "USB 重定向已禁用"
}
```

---

## 8. 故障诊断 API

### 8.1 收集蓝屏日志
```http
POST /api/v1/diagnostic/collect-bsod
```

**请求体：**
```json
{
  "output_path": "C:\\DiagnosticLogs"
}
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "task_id": "task_bsod_20261201_103035",
    "files_found": 3
  }
}
```

### 8.2 设置转储类型
```http
PUT /api/v1/diagnostic/dump-type
```

**请求体：**
```json
{
  "type": "small"  // small | kernel | complete | automatic
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "转储类型已设置为小内存转储"
}
```

### 8.3 查询转储配置
```http
GET /api/v1/diagnostic/dump-type
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "current_type": "small",
    "dump_file_path": "C:\\Windows\\MEMORY.DMP"
  }
}
```

---

## 9. 配置管理 API

### 9.1 获取配置
```http
GET /api/v1/config
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "paths": {
      "driver_backup": "D:\\DriverBackup",
      "driver_install": "D:\\DriverBackup",
      "patch_download": "D:\\WinPatches",
      "log_output": "C:\\AdlinkMaintenanceTool\\Logs"
    },
    "default_plan": "default"
  }
}
```

### 9.2 更新配置
```http
PUT /api/v1/config
```

**请求体：**
```json
{
  "paths": {
    "driver_backup": "E:\\Backup\\Drivers",
    "log_output": "E:\\Logs"
  }
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "配置已更新"
}
```

### 9.3 获取执行计划列表
```http
GET /api/v1/config/plans
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "plans": [
      {
        "name": "default",
        "display_name": "工控机标准优化",
        "tasks": [
          "driver_update",
          "windows_update",
          "disable_usb_power_save",
          "disable_usb_redirect",
          "disable_sleep",
          "set_high_performance"
        ]
      },
      {
        "name": "factory",
        "display_name": "工厂批量部署",
        "tasks": [
          "driver_update",
          "disable_usb_power_save",
          "set_high_performance"
        ]
      }
    ]
  }
}
```

### 9.4 保存执行计划
```http
POST /api/v1/config/plans
```

**请求体：**
```json
{
  "name": "custom_plan",
  "display_name": "自定义方案",
  "tasks": [
    "driver_update",
    "disable_sleep"
  ]
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "执行计划已保存"
}
```

### 9.5 导出配置
```http
GET /api/v1/config/export
```

**响应示例：**
```json
{
  "success": true,
  "data": {
    "version": "1.0",
    "paths": { ... },
    "plans": [ ... ]
  }
}
```

### 9.6 导入配置
```http
POST /api/v1/config/import
```

**请求体：**
```json
{
  "config": {
    "version": "1.0",
    "paths": { ... },
    "plans": [ ... ]
  }
}
```

**响应示例：**
```json
{
  "success": true,
  "message": "配置已导入"
}
```

---

## 10. WebSocket 实时推送

### 10.1 连接
```javascript
const ws = new WebSocket('ws://localhost:3000/ws');
```

### 10.2 订阅任务频道
```json
{
  "action": "subscribe",
  "channel": "task_20261201_103015_abc123"
}
```

### 10.3 实时日志推送
```json
{
  "type": "log",
  "channel": "task_20261201_103015_abc123",
  "data": {
    "timestamp": "2026-12-01T10:30:16Z",
    "level": "info",
    "message": "正在下载驱动包..."
  }
}
```

### 10.4 进度更新推送
```json
{
  "type": "progress",
  "channel": "task_20261201_103015_abc123",
  "data": {
    "current_step": 3,
    "total_steps": 6,
    "percent": 50,
    "current_task": "disable_usb_power_save",
    "current_task_name": "禁用 USB 节能"
  }
}
```

### 10.5 任务完成推送
```json
{
  "type": "task_complete",
  "channel": "task_20261201_103015_abc123",
  "data": {
    "status": "completed",
    "message": "所有操作执行完成",
    "results": [ ... ]
  }
}
```

---

## 11. 错误代码

| 错误代码 | 描述 |
|---------|------|
| `INVALID_REQUEST` | 请求参数无效 |
| `TASK_NOT_FOUND` | 任务不存在 |
| `TASK_ALREADY_RUNNING` | 任务已在运行中 |
| `PLAN_NOT_FOUND` | 执行计划不存在 |
| `PERMISSION_DENIED` | 权限不足（非管理员） |
| `SCRIPT_EXECUTION_FAILED` | 脚本执行失败 |
| `DRIVER_NOT_FOUND` | 驱动未找到 |
| `NETWORK_ERROR` | 网络错误（无法下载） |
| `DISK_SPACE_INSUFFICIENT` | 磁盘空间不足 |
| `SYSTEM_NOT_SUPPORTED` | 系统不支持此操作 |
| `CONFIG_INVALID` | 配置文件无效 |

---

## 12. 认证（可选）

如果需要在网络环境部署，建议添加 API Key 认证：

```http
Authorization: Bearer <api_key>
```

---

## 13. API 测试示例

### 使用 curl 测试

**获取系统状态：**
```bash
curl http://localhost:3000/api/v1/system/status
```

**执行优化：**
```bash
curl -X POST http://localhost:3000/api/v1/tasks/execute \
  -H "Content-Type: application/json" \
  -d '{
    "plan_name": "default",
    "options": {
      "auto_reboot": false
    }
  }'
```

**查询任务状态：**
```bash
curl http://localhost:3000/api/v1/tasks/task_20261201_103015_abc123
```

---

## 14. 前端开发指南

### 14.1 推荐技术栈
- **框架**：Vue 3 / React / Svelte（任选）
- **HTTP 客户端**：Axios / Fetch API
- **WebSocket 客户端**：原生 WebSocket API
- **状态管理**：Pinia / Zustand（可选）

### 14.2 API 客户端封装示例

```javascript
// api.js
class MaintenanceAPI {
  constructor(baseURL = 'http://localhost:3000/api/v1') {
    this.baseURL = baseURL;
    this.ws = null;
  }

  async getSystemStatus() {
    const response = await fetch(`${this.baseURL}/system/status`);
    return response.json();
  }

  async executeTask(planName, options = {}) {
    const response = await fetch(`${this.baseURL}/tasks/execute`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ plan_name: planName, options })
    });
    return response.json();
  }

  async getTaskStatus(taskId) {
    const response = await fetch(`${this.baseURL}/tasks/${taskId}`);
    return response.json();
  }

  subscribeTask(taskId, onLog, onProgress, onComplete) {
    this.ws = new WebSocket('ws://localhost:3000/ws');
    
    this.ws.onopen = () => {
      this.ws.send(JSON.stringify({
        action: 'subscribe',
        channel: taskId
      }));
    };

    this.ws.onmessage = (event) => {
      const message = JSON.parse(event.data);
      
      switch (message.type) {
        case 'log':
          onLog(message.data);
          break;
        case 'progress':
          onProgress(message.data);
          break;
        case 'task_complete':
          onComplete(message.data);
          this.ws.close();
          break;
      }
    };
  }

  disconnect() {
    if (this.ws) {
      this.ws.close();
      this.ws = null;
    }
  }
}

export default new MaintenanceAPI();
```

---

## 15. CLI 工具集成示例

```bash
# 查询状态
maintenance-tool status

# 执行优化
maintenance-tool execute --plan default

# 更新驱动
maintenance-tool driver update --mode online

# 设置电源模式
maintenance-tool power --mode high-performance

# 禁用 USB 节能
maintenance-tool power --usb-suspend disable

# 收集蓝屏日志
maintenance-tool diagnostic --collect-bsod --output /path/to/logs
```

---

**文档结束**
