#!/usr/bin/env python3
"""
ADLINK 工控机维护工具 - CLI 客户端

用途：命令行方式调用后端 API，适用于脚本自动化和工厂批处理

依赖：
    pip install requests

使用示例：
    # 查询系统状态
    ./maintenance_cli.py status

    # 执行优化
    ./maintenance_cli.py optimize

    # 更新驱动
    ./maintenance_cli.py driver update --mode online

    # 设置电源模式
    ./maintenance_cli.py power --mode high

    # 禁用 USB 节能
    ./maintenance_cli.py power --usb-suspend disable

    # 收集蓝屏日志
    ./maintenance_cli.py diagnostic --collect-bsod

工厂批处理示例：
    # 使用配置文件批量执行
    ./maintenance_cli.py execute --config factory_plan.json --silent
"""

import sys
import json
import time
import argparse
import requests
from datetime import datetime

class MaintenanceCLI:
    def __init__(self, api_url='http://localhost:3000/api/v1'):
        self.api_url = api_url
        self.session = requests.Session()

    def _request(self, method, endpoint, data=None):
        """发送 HTTP 请求"""
        url = f"{self.api_url}{endpoint}"

        try:
            if method == 'GET':
                response = self.session.get(url)
            elif method == 'POST':
                response = self.session.post(url, json=data)
            elif method == 'PUT':
                response = self.session.put(url, json=data)
            elif method == 'DELETE':
                response = self.session.delete(url)
            else:
                raise ValueError(f"不支持的 HTTP 方法: {method}")

            return response.json()

        except requests.exceptions.ConnectionError:
            print("❌ 错误: 无法连接到后端服务")
            print(f"   请确保后端服务已启动: {self.api_url}")
            sys.exit(1)

        except Exception as e:
            print(f"❌ 请求失败: {e}")
            sys.exit(1)

    def _print_result(self, result):
        """打印响应结果"""
        if result.get('success'):
            print("✓ " + result.get('message', '操作成功'))

            if 'data' in result and result['data']:
                print("\n详细信息:")
                self._print_data(result['data'])
        else:
            error = result.get('error', {})
            print(f"❌ 错误: {error.get('message', '未知错误')}")

            if error.get('details'):
                print(f"   {error['details']}")

            sys.exit(1)

    def _print_data(self, data, indent=2):
        """递归打印数据"""
        if isinstance(data, dict):
            for key, value in data.items():
                if isinstance(value, (dict, list)):
                    print(f"{' ' * indent}{key}:")
                    self._print_data(value, indent + 2)
                else:
                    print(f"{' ' * indent}{key}: {value}")
        elif isinstance(data, list):
            for item in data:
                self._print_data(item, indent)
                print()
        else:
            print(f"{' ' * indent}{data}")

    # ==================== 命令实现 ====================

    def status(self):
        """查询系统状态"""
        print("正在查询系统状态...")
        result = self._request('GET', '/system/status')

        if result.get('success'):
            data = result['data']
            print("\n📊 系统状态\n")
            print(f"  产品型号:   {data['product_model']}")
            print(f"  BIOS 版本:  {data['bios_version']}")
            print(f"  操作系统:   {data['os_version']}")
            print(f"  处理器:     {data['cpu']}")
            print(f"  内存:       {data['memory']}")
            print(f"\n  驱动状态:   {data['driver_status']}")
            print(f"  补丁状态:   {data['patch_status']} ({data['patch_count']} 个可用)")
            print(f"  电源模式:   {data['power_mode']}")
            print(f"  USB 节能:   {'已禁用' if not data['usb_power_save'] else '已启用'}")
            print(f"  睡眠功能:   {'已禁用' if not data['sleep_enabled'] else '已启用'}")

    def optimize(self, plan='default', silent=False):
        """执行优化流程"""
        print(f"正在执行优化计划: {plan}")

        result = self._request('POST', '/tasks/execute', {
            'plan_name': plan,
            'options': {
                'auto_reboot': False,
                'continue_on_error': True
            }
        })

        if result.get('success'):
            task_id = result['data']['task_id']
            print(f"✓ 任务已启动: {task_id}")

            if not silent:
                self._monitor_task(task_id)

    def _monitor_task(self, task_id):
        """监控任务进度"""
        print("\n监控任务进度...\n")

        while True:
            result = self._request('GET', f'/tasks/{task_id}')

            if result.get('success'):
                data = result['data']
                status = data['status']
                progress = data.get('progress', {})

                if status == 'running':
                    percent = progress.get('percent', 0)
                    current_task = progress.get('current_task_name', '执行中')
                    print(f"\r  [{percent:3d}%] {current_task}...", end='', flush=True)
                    time.sleep(1)

                elif status == 'completed':
                    print("\n\n✓ 任务执行完成\n")

                    for item in data.get('results', []):
                        status_icon = "✓" if item['status'] == 'completed' else "✗"
                        print(f"  {status_icon} {item['task']}: {item['message']}")

                    break

                elif status == 'failed':
                    print("\n\n❌ 任务执行失败\n")

                    for item in data.get('results', []):
                        if item['status'] == 'failed':
                            print(f"  ✗ {item['task']}: {item['message']}")

                    sys.exit(1)

                else:
                    print(f"\n任务状态: {status}")
                    break

    def driver_update(self, mode='online'):
        """更新驱动"""
        print(f"正在更新驱动 (模式: {mode})...")

        result = self._request('POST', '/drivers/update', {
            'mode': mode,
            'drivers': ['all']
        })

        if result.get('success'):
            task_id = result['data']['task_id']
            print(f"✓ 驱动更新任务已启动: {task_id}")
            self._monitor_task(task_id)

    def driver_backup(self, path='D:\\DriverBackup'):
        """备份驱动"""
        print(f"正在备份驱动到: {path}")

        result = self._request('POST', '/drivers/backup', {
            'backup_path': path
        })

        self._print_result(result)

    def driver_list(self):
        """查询驱动列表"""
        print("正在查询驱动列表...")

        result = self._request('GET', '/drivers/list')

        if result.get('success'):
            drivers = result['data']['drivers']
            print(f"\n📦 已安装驱动 ({len(drivers)} 个)\n")

            for driver in drivers:
                update_flag = " [有更新]" if driver.get('update_available') else ""
                print(f"  • {driver['name']}{update_flag}")
                print(f"    类别: {driver['category']} | 大小: {driver['size_mb']} MB")
                print()

    def power_mode(self, mode):
        """设置电源模式"""
        mode_map = {
            'high': 'high_performance',
            'balanced': 'balanced',
            'saver': 'power_saver'
        }

        api_mode = mode_map.get(mode, mode)
        print(f"正在设置电源模式: {api_mode}")

        result = self._request('PUT', '/power/mode', {'mode': api_mode})
        self._print_result(result)

    def power_usb_suspend(self, action):
        """USB 节能管理"""
        enabled = (action == 'enable')
        print(f"正在{'启用' if enabled else '禁用'} USB 节能...")

        result = self._request('PUT', '/power/usb-selective-suspend', {
            'enabled': enabled
        })
        self._print_result(result)

    def power_sleep(self, action):
        """睡眠/休眠管理"""
        enabled = (action == 'enable')
        print(f"正在{'启用' if enabled else '禁用'}睡眠/休眠...")

        result = self._request('PUT', '/power/sleep', {
            'sleep_enabled': enabled,
            'hibernate_enabled': enabled
        })
        self._print_result(result)

    def diagnostic_bsod(self, output_path='C:\\DiagnosticLogs'):
        """收集蓝屏日志"""
        print(f"正在收集蓝屏日志到: {output_path}")

        result = self._request('POST', '/diagnostic/collect-bsod', {
            'output_path': output_path
        })

        if result.get('success'):
            files_found = result['data'].get('files_found', 0)
            print(f"✓ 收集完成，找到 {files_found} 个文件")

    def execute_config(self, config_file, silent=False):
        """从配置文件执行"""
        print(f"正在加载配置文件: {config_file}")

        try:
            with open(config_file, 'r', encoding='utf-8') as f:
                config = json.load(f)
        except FileNotFoundError:
            print(f"❌ 错误: 配置文件不存在: {config_file}")
            sys.exit(1)
        except json.JSONDecodeError as e:
            print(f"❌ 错误: 配置文件格式错误: {e}")
            sys.exit(1)

        plan_name = config.get('plan_name', 'custom')
        tasks = config.get('tasks', [])

        print(f"执行计划: {plan_name}")
        print(f"任务数量: {len(tasks)}")

        result = self._request('POST', '/tasks/execute', {
            'plan_name': plan_name,
            'tasks': tasks,
            'options': config.get('options', {})
        })

        if result.get('success'):
            task_id = result['data']['task_id']
            print(f"✓ 任务已启动: {task_id}")

            if not silent:
                self._monitor_task(task_id)


def main():
    parser = argparse.ArgumentParser(
        description='ADLINK 工控机维护工具 - CLI 客户端',
        formatter_class=argparse.RawDescriptionHelpFormatter
    )

    parser.add_argument('--api-url', default='http://localhost:3000/api/v1',
                       help='后端 API 地址')

    subparsers = parser.add_subparsers(dest='command', help='命令')

    # 状态查询
    subparsers.add_parser('status', help='查询系统状态')

    # 优化
    optimize_parser = subparsers.add_parser('optimize', help='执行优化')
    optimize_parser.add_argument('--plan', default='default', help='执行计划名称')
    optimize_parser.add_argument('--silent', action='store_true', help='静默模式')

    # 驱动管理
    driver_parser = subparsers.add_parser('driver', help='驱动管理')
    driver_subparsers = driver_parser.add_subparsers(dest='driver_action')

    driver_update_parser = driver_subparsers.add_parser('update', help='更新驱动')
    driver_update_parser.add_argument('--mode', default='online',
                                     choices=['online', 'offline'])

    driver_backup_parser = driver_subparsers.add_parser('backup', help='备份驱动')
    driver_backup_parser.add_argument('--path', default='D:\\DriverBackup')

    driver_subparsers.add_parser('list', help='查询驱动列表')

    # 电源管理
    power_parser = subparsers.add_parser('power', help='电源管理')
    power_parser.add_argument('--mode', choices=['high', 'balanced', 'saver'],
                             help='电源模式')
    power_parser.add_argument('--usb-suspend', choices=['enable', 'disable'],
                             help='USB 节能')
    power_parser.add_argument('--sleep', choices=['enable', 'disable'],
                             help='睡眠/休眠')

    # 故障诊断
    diagnostic_parser = subparsers.add_parser('diagnostic', help='故障诊断')
    diagnostic_parser.add_argument('--collect-bsod', action='store_true',
                                  help='收集蓝屏日志')
    diagnostic_parser.add_argument('--output', default='C:\\DiagnosticLogs',
                                  help='日志输出路径')

    # 配置文件执行
    execute_parser = subparsers.add_parser('execute', help='执行配置文件')
    execute_parser.add_argument('--config', required=True, help='配置文件路径')
    execute_parser.add_argument('--silent', action='store_true', help='静默模式')

    args = parser.parse_args()

    if not args.command:
        parser.print_help()
        sys.exit(1)

    cli = MaintenanceCLI(args.api_url)

    try:
        if args.command == 'status':
            cli.status()

        elif args.command == 'optimize':
            cli.optimize(args.plan, args.silent)

        elif args.command == 'driver':
            if args.driver_action == 'update':
                cli.driver_update(args.mode)
            elif args.driver_action == 'backup':
                cli.driver_backup(args.path)
            elif args.driver_action == 'list':
                cli.driver_list()
            else:
                driver_parser.print_help()

        elif args.command == 'power':
            if args.mode:
                cli.power_mode(args.mode)
            elif args.usb_suspend:
                cli.power_usb_suspend(args.usb_suspend)
            elif args.sleep:
                cli.power_sleep(args.sleep)
            else:
                power_parser.print_help()

        elif args.command == 'diagnostic':
            if args.collect_bsod:
                cli.diagnostic_bsod(args.output)
            else:
                diagnostic_parser.print_help()

        elif args.command == 'execute':
            cli.execute_config(args.config, args.silent)

    except KeyboardInterrupt:
        print("\n\n操作已取消")
        sys.exit(0)


if __name__ == '__main__':
    main()
