export type Sensor = {
    id: string;
    name: string;
    kind: 'temperature' | 'fan' | 'voltage';
    value: number;
    limit?: number | null;
    nominal?: number | null;
    source: string;
};

export type Metric = { value: number | string | boolean; source: string };
export type Disk = {
    id: string;
    model: string;
    bus_type: string;
    media_type: string;
    health: string;
    storage_status: string;
    nvme_status?: string;
    smartctl_status?: string;
    metrics: Record<string, Metric | undefined>;
};

export type Snapshot = {
    sampled_at: number;
    sensors: Sensor[];
    disks: Disk[];
    sources: { source: string; status: string; detail?: string }[];
};

export function voltageDeviation(value: number, nominal: number): number {
    return Math.round((value / nominal - 1) * 10_000) / 100;
}

export function getAlerts(snapshot: Snapshot): string[] {
    const alerts: string[] = [];
    for (const sensor of snapshot.sensors) {
        if (sensor.kind === 'temperature' && sensor.limit != null && sensor.value >= sensor.limit) {
            alerts.push(sensor.name + ' 达到固件临界温度 ' + sensor.limit + ' °C');
        }
        const nominal = sensor.nominal;
        if (sensor.kind === 'voltage' && nominal &&
            (sensor.value < nominal * 0.95 - 1e-9 || sensor.value > nominal * 1.05 + 1e-9)) {
            alerts.push(sensor.name + ' 超出标称 ' + sensor.nominal + ' V 的 ±5% 参考范围');
        }
    }
    for (const disk of snapshot.disks) {
        const { metrics, model } = disk;
        if (disk.health === 'warning' || disk.health === 'unhealthy' ||
            metrics.predict_failure?.value === true || Number(metrics.critical_warning?.value) > 0) {
            alerts.push(model + ' 报告磁盘健康警告');
        }
        const life = metrics.life_remaining_pct?.value;
        if (typeof life === 'number' && life <= 10) {
            alerts.push(model + ' 剩余寿命 ' + life + '%');
        }
        if (['media_errors', 'read_uncorrected', 'write_uncorrected', 'pending_sectors',
            'reallocated_sectors', 'offline_uncorrectable_sectors'].some(key => Number(metrics[key]?.value) > 0)) {
            alerts.push(model + ' 报告扇区或介质错误，请查看磁盘指标');
        }
    }
    return alerts;
}
