export type Point = { t: number; v: number | null };
export type TimeWindow = { start_ms: number; end_ms: number };

const gapMs = 3000;

function axisStep(value: number) {
    const magnitude = 10 ** Math.floor(Math.log10(value));
    const subdivisions = [1, 2, 2.5, 5, 10];
    return (subdivisions.find(step => step * magnitude >= value) ?? 10) * magnitude;
}

export function rangeFor(defaultMax: number, points: Point[]) {
    let min = 0;
    let max = defaultMax;
    for (const { v } of points) {
        if (v === null || !Number.isFinite(v)) continue;
        min = Math.min(min, v);
        max = Math.max(max, v);
    }
    const step = axisStep((max - min) / 4);
    return { min: min < 0 ? Math.floor(min / step) * step : 0,
        max: max > defaultMax ? Math.ceil(max / (2 * step)) * 2 * step : defaultMax };
}

export function splitSegments<T extends Point>(points: T[], maxGap = gapMs): T[][] {
    const segments: T[][] = [];
    let group: T[] = [];
    for (const point of points.filter(point => Number.isFinite(point.t)).sort((a, b) => a.t - b.t)) {
        const previous = group.at(-1);
        if (point.v === null || !Number.isFinite(point.v) || (previous && point.t - previous.t > maxGap)) {
            if (group.length) segments.push(group);
            group = [];
        }
        if (point.v !== null && Number.isFinite(point.v)) group.push(point);
    }
    if (group.length) segments.push(group);
    return segments;
}

export function bucketExtrema<T extends Point>(points: T[], window: TimeWindow, pixelWidth: number): T[] {
    const width = Math.max(1, Math.floor(pixelWidth));
    const span = Math.max(1, window.end_ms - window.start_ms);
    const bucketAt = (point: T) => Math.min(width - 1, Math.max(0, Math.floor((point.t - window.start_ms) * width / span)));
    const result: T[] = [];
    for (let start = 0; start < points.length;) {
        let end = start + 1;
        let minimum = start;
        let maximum = start;
        const bucket = bucketAt(points[start]);
        while (end < points.length && bucketAt(points[end]) === bucket) {
            if ((points[end].v ?? 0) < (points[minimum].v ?? 0)) minimum = end;
            if ((points[end].v ?? 0) > (points[maximum].v ?? 0)) maximum = end;
            end += 1;
        }
        const indices = [...new Set([start, minimum, maximum, end - 1])].sort((a, b) => a - b);
        for (const index of indices) result.push(points[index]);
        start = end;
    }
    return result;
}

export function nearestPoint<T extends Point>(points: T[], time: number, tolerance = gapMs / 2): T | undefined {
    let low = 0;
    let high = points.length;
    while (low < high) {
        const mid = (low + high) >>> 1;
        if (points[mid].t < time) low = mid + 1;
        else high = mid;
    }
    const after = points[low];
    const before = points[low - 1];
    const closest = !after || (before && time - before.t < after.t - time) ? before : after;
    return closest && Math.abs(closest.t - time) <= tolerance ? closest : undefined;
}
