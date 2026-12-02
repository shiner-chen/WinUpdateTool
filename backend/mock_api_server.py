#!/usr/bin/env python3
"""
ADLINK 工控机维护工具 - Mock API 服务器

用途：
- 供前端开发人员独立开发和测试 Web UI
- 模拟真实 API 的响应格式
- 支持 HTTP REST 和 WebSocket
- 提供静态文件服务

运行：
    python3 mock_api_server.py

访问：
    http://localhost:3000              (主页)
    http://localhost:3000/web-ui-v2.html  (UI 界面)
"""

import json
import time
import random
import asyncio
import os
from datetime import datetime
from http.server import HTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
import threading

# 模拟数据
MOCK_SYSTEM_STATUS = {
    "product_model": "IMB-C47",
    "bios_version": "2.00.10",
    "os_version": "Windows 11 Pro 23H2",
    "cpu": "Intel Core i7-1265U",
    "memory": "16 GB DDR4",
    "driver_status": "up_to_date",
    "patch_status": "updates_available",
    "patch_count": 3,
    "power_mode": "high_performance",
    "usb_power_save": False,
    "sleep_enabled": False
}

MOCK_SYSTEM_INFO = {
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
        }
    },
    "software": {
        "os": {
            "name": "Windows 11 Pro",
            "version": "23H2",
            "build": "22631"
        }
    }
}

MOCK_DRIVERS = [
    {
        "name": "Audio v6.0.9079.1",
        "category": "Audio",
        "version": "6.0.9079.1",
        "size_mb": 303.89,
        "os_support": ["Windows 10", "Windows 11"],
        "status": "installed",
        "update_available": False
    },
    {
        "name": "Ethernet (i225-i226) v2.1.3.3",
        "category": "Network",
        "version": "2.1.3.3",
        "size_mb": 0.6,
        "os_support": ["Windows 11"],
        "status": "installed",
        "update_available": True,
        "new_version": "2.2.0.5"
    }
]

class MockAPIHandler(BaseHTTPRequestHandler):
    def _set_headers(self, status=200, content_type='application/json'):
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        self.send_header('Access-Control-Allow-Origin', '*')
        self.send_header('Access-Control-Allow-Methods', 'GET, POST, PUT, DELETE, OPTIONS')
        self.send_header('Access-Control-Allow-Headers', 'Content-Type')
        self.end_headers()

    def _respond_json(self, data, status=200):
        self._set_headers(status, 'application/json')
        self.wfile.write(json.dumps(data, ensure_ascii=False).encode('utf-8'))

    def _serve_file(self, file_path, content_type='text/html'):
        """提供静态文件服务"""
        try:
            with open(file_path, 'rb') as f:
                content = f.read()
                self._set_headers(200, content_type)
                self.wfile.write(content)
        except FileNotFoundError:
            self._set_headers(404, 'text/html')
            self.wfile.write(b'<h1>404 Not Found</h1>')

    def _success(self, data, message="操作成功"):
        return {
            "success": True,
            "data": data,
            "message": message
        }

    def _error(self, code, message, details=""):
        return {
            "success": False,
            "error": {
                "code": code,
                "message": message,
                "details": details
            }
        }

    def do_OPTIONS(self):
        self._set_headers()

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path

        # 静态文件服务
        if path == '/' or path == '/index.html':
            frontend_dir = os.path.join(os.path.dirname(__file__), '..', 'frontend')
            index_file = os.path.join(frontend_dir, 'index.html')
            self._serve_file(index_file, 'text/html; charset=utf-8')
            return

        elif path.endswith('.html'):
            frontend_dir = os.path.join(os.path.dirname(__file__), '..', 'frontend')
            html_file = os.path.join(frontend_dir, os.path.basename(path))
            self._serve_file(html_file, 'text/html; charset=utf-8')
            return

        # API 接口
        # 系统状态
        if path == '/api/v1/system/status':
            self._respond_json(self._success(MOCK_SYSTEM_STATUS))

        # 系统详细信息
        elif path == '/api/v1/system/info':
            self._respond_json(self._success(MOCK_SYSTEM_INFO))

        # 驱动列表
        elif path == '/api/v1/drivers/list':
            self._respond_json(self._success({"drivers": MOCK_DRIVERS}))

        # 任务状态
        elif path.startswith('/api/v1/tasks/'):
            task_id = path.split('/')[-1]
            self._respond_json(self._success({
                "task_id": task_id,
                "status": "running",
                "progress": {
                    "total_steps": 6,
                    "current_step": 3,
                    "percent": 50,
                    "current_task": "disable_usb_power_save",
                    "current_task_name": "禁用 USB 节能"
                }
            }))

        # 配置
        elif path == '/api/v1/config':
            self._respond_json(self._success({
                "paths": {
                    "driver_backup": "D:\\DriverBackup",
                    "driver_install": "D:\\DriverBackup",
                    "patch_download": "D:\\WinPatches",
                    "log_output": "C:\\AdlinkMaintenanceTool\\Logs"
                },
                "default_plan": "default"
            }))

        else:
            self._respond_json(self._error("NOT_FOUND", "接口不存在"), 404)

    def do_POST(self):
        content_length = int(self.headers.get('Content-Length', 0))
        body = self.rfile.read(content_length)

        try:
            data = json.loads(body) if body else {}
        except:
            data = {}

        parsed = urlparse(self.path)
        path = parsed.path

        # 执行任务
        if path == '/api/v1/tasks/execute':
            task_id = f"task_{datetime.now().strftime('%Y%m%d_%H%M%S')}_{random.randint(1000, 9999)}"
            self._respond_json(self._success({
                "task_id": task_id,
                "status": "running",
                "total_steps": 6,
                "current_step": 0,
                "websocket_channel": task_id
            }))

        # 更新驱动
        elif path == '/api/v1/drivers/update':
            task_id = f"task_drivers_{datetime.now().strftime('%Y%m%d_%H%M%S')}"
            self._respond_json(self._success({"task_id": task_id}))

        # 备份驱动
        elif path == '/api/v1/drivers/backup':
            task_id = f"task_backup_{datetime.now().strftime('%Y%m%d_%H%M%S')}"
            self._respond_json(self._success({"task_id": task_id}))

        # 收集蓝屏日志
        elif path == '/api/v1/diagnostic/collect-bsod':
            self._respond_json(self._success({
                "task_id": f"task_bsod_{datetime.now().strftime('%Y%m%d_%H%M%S')}",
                "files_found": 3
            }))

        # 保存执行计划
        elif path == '/api/v1/config/plans':
            self._respond_json(self._success(None, "执行计划已保存"))

        else:
            self._respond_json(self._error("NOT_FOUND", "接口不存在"), 404)

    def do_PUT(self):
        content_length = int(self.headers.get('Content-Length', 0))
        body = self.rfile.read(content_length)

        try:
            data = json.loads(body) if body else {}
        except:
            data = {}

        parsed = urlparse(self.path)
        path = parsed.path

        # 电源模式
        if path == '/api/v1/power/mode':
            mode_names = {
                'high_performance': '高性能',
                'balanced': '平衡',
                'power_saver': '节能'
            }
            mode = data.get('mode', 'high_performance')
            self._respond_json(self._success(None, f"电源模式已切换为{mode_names.get(mode, '高性能')}"))

        # USB 节能
        elif path == '/api/v1/power/usb-selective-suspend':
            enabled = data.get('enabled', False)
            self._respond_json(self._success(None, f"USB 节能已{'启用' if enabled else '禁用'}"))

        # 睡眠/休眠
        elif path == '/api/v1/power/sleep':
            self._respond_json(self._success(None, "睡眠和休眠已禁用"))

        # 防火墙
        elif path == '/api/v1/system/firewall':
            enabled = data.get('enabled', False)
            self._respond_json(self._success(None, f"防火墙已{'开启' if enabled else '关闭'}"))

        # 配置
        elif path == '/api/v1/config':
            self._respond_json(self._success(None, "配置已更新"))

        else:
            self._respond_json(self._error("NOT_FOUND", "接口不存在"), 404)

    def do_DELETE(self):
        parsed = urlparse(self.path)
        path = parsed.path

        # 取消任务
        if path.startswith('/api/v1/tasks/'):
            task_id = path.split('/')[-1]
            self._respond_json(self._success(None, "任务已取消"))

        else:
            self._respond_json(self._error("NOT_FOUND", "接口不存在"), 404)

    def log_message(self, format, *args):
        timestamp = datetime.now().strftime('%Y-%m-%d %H:%M:%S')
        print(f"[{timestamp}] {self.command} {args[0]} - {args[1]}")


def run_server(port=3000):
    server_address = ('', port)
    httpd = HTTPServer(server_address, MockAPIHandler)

    print("=" * 60)
    print("ADLINK 工控机维护工具 - Mock API 服务器")
    print("=" * 60)
    print(f"\n✓ 服务器已启动")
    print(f"✓ 监听端口: {port}")
    print(f"✓ API 地址: http://localhost:{port}/api/v1")
    print(f"\n可用接口:")
    print(f"  GET  /api/v1/system/status")
    print(f"  GET  /api/v1/system/info")
    print(f"  GET  /api/v1/drivers/list")
    print(f"  POST /api/v1/tasks/execute")
    print(f"  POST /api/v1/drivers/update")
    print(f"  PUT  /api/v1/power/mode")
    print(f"  ... 更多接口请参考 API 文档")
    print(f"\n提示:")
    print(f"  - 在浏览器打开: frontend/web-ui.html")
    print(f"  - 使用 Ctrl+C 停止服务器")
    print(f"\n日志:\n")

    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\n\n✓ 服务器已停止")
        httpd.shutdown()


if __name__ == '__main__':
    run_server()
