using System.Text.Json;
using Adlink.Sensors.Monitoring;

internal static class LeaseChecks
{
    internal static async Task Run()
    {
        var clock = new ManualClock();
        using var monitor = new MonitorSession(clock);
        await Request("consumer.renew", new { consumer_id = "page" });
        var first = await Next(0);
        clock.Advance(6);
        await Request("consumer.renew", new { consumer_id = "overlay" });
        var overlay = await Next(first);
        clock.Advance(5);
        var pageExpired = await Next(overlay);
        if (pageExpired <= overlay) throw new InvalidOperationException("The younger overlay lease must keep sampling active.");
        clock.Advance(6);
        await Task.Delay(600);
        if (await Sequence() != pageExpired) throw new InvalidOperationException("Both expired consumers must leave sampling idle.");
        Console.WriteLine("Independent consumer deadlines passed with a controlled clock.");

        async Task<long> Next(long current)
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(8));
            while (true)
            {
                var sequence = await Sequence();
                if (sequence > current) return sequence;
                await Task.Delay(50, timeout.Token);
            }
        }

        async Task<long> Sequence()
        {
            var snapshot = JsonSerializer.SerializeToElement(await Request("snapshot", new { history = false }), Protocol.Json);
            return snapshot.GetProperty("sequence").GetInt64();
        }

        Task<object?> Request(string action, object payload) => monitor.Execute(action, JsonSerializer.SerializeToElement(payload));
    }

    private sealed class ManualClock : TimeProvider
    {
        private long elapsedTicks;
        public override long TimestampFrequency => TimeSpan.TicksPerSecond;
        public override long GetTimestamp() => Interlocked.Read(ref elapsedTicks);
        public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch.AddTicks(GetTimestamp());
        public void Advance(int seconds) => Interlocked.Add(ref elapsedTicks, TimeSpan.FromSeconds(seconds).Ticks);
    }
}
