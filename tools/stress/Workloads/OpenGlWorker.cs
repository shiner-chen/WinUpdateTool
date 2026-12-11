using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace Adlink.Stress;

internal static class OpenGlWorker
{
    private const int Width = 3840;
    private const int Height = 2160;
    private const int PulseWidth = 1920;
    private const int PulseHeight = 1080;
    private const int Layers = 8;
    private const int CheckSize = 64;
    private const int CheckIterations = 128;

    internal static int Run(string[] args)
    {
        bool probe = args is ["--probe"];
        int seconds = 0;
        if (!probe && (args.Length == 0 || !int.TryParse(args[0], out seconds) || seconds is < 1 or > 86_400 ||
            args.Skip(1).Any(argument => argument is not ("--idle" or "--overdraw"))))
        {
            Write(new { @event = "fatal", message = "Expected --probe or a duration, optionally followed by --idle or --overdraw." });
            return 2;
        }

        try
        {
            if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException("The WGL worker requires Windows.");
            bool pulse = args.Contains("--overdraw");
            using var context = new OpenGlContext();
            var gl = new OpenGl(context, pulse ? PulseWidth : Width, pulse ? PulseHeight : Height);
            if (probe)
            {
                gl.RenderFrame(false, 0, () => true);
                if (!gl.Check()) throw new InvalidOperationException("OpenGL integer readback differs from the expected result.");
            }
            Write(new { @event = "device", api = "opengl", name = gl.Renderer, rt = false, res = $"{gl.Width}x{gl.Height}" });
            if (probe) return 0;

            var control = new Control(!args.Contains("--idle"));
            var input = new Thread(control.ReadCommands) { IsBackground = true, Name = "OpenGL worker control" };
            input.Start();
            var clock = Stopwatch.StartNew();
            long checks = 0, errors = 0, frames = 0, previousFrames = 0;
            double checkAt = 0, statusAt = 0;
            bool? applied = null;
            bool Active() => !control.Stopped && control.Active && clock.Elapsed.TotalSeconds < seconds;
            while (!control.Stopped && clock.Elapsed.TotalSeconds < seconds)
            {
                bool active = control.Active;
                if (active != applied)
                {
                    applied = active;
                    Write(new { @event = "gate", active });
                }
                if (active)
                {
                    if (gl.RenderFrame(pulse, clock.Elapsed.TotalSeconds, Active)) frames++;
                    if (Active() && clock.Elapsed.TotalSeconds >= checkAt)
                    {
                        checks++;
                        if (!gl.Check()) errors++;
                        checkAt = clock.Elapsed.TotalSeconds + 1;
                    }
                }
                else
                    Thread.Sleep(5);

                double now = clock.Elapsed.TotalSeconds;
                if (now - statusAt < 1) continue;
                Write(new { @event = "status", checks, errors, fps = (frames - previousFrames) / (now - statusAt),
                    layers = Layers, compute = pulse ? "Blended overdraw" : "Ray marching and blended overdraw" });
                previousFrames = frames;
                statusAt = now;
            }
            Write(new { @event = "done", checks, errors, frames });
            return 0;
        }
        catch (Exception error)
        {
            Write(new { @event = "fatal", message = error.Message });
            return 1;
        }
    }

    private static void Write<T>(T message) => Console.WriteLine(JsonSerializer.Serialize(message));

    private sealed class Control(bool active)
    {
        internal volatile bool Active = active;
        internal volatile bool Stopped;

        internal void ReadCommands()
        {
            try
            {
                while (Console.ReadLine() is { } command)
                {
                    switch (command.Trim())
                    {
                        case "active 0": Active = false; break;
                        case "active 1": Active = true; break;
                        case "stop": return;
                    }
                }
            }
            catch (IOException) { }
            finally { Stopped = true; }
        }
    }

    private sealed class OpenGl
    {
        private const uint Blend = 0x0BE2;
        private const uint Texture2D = 0x0DE1;
        private const uint ColorAttachment = 0x8CE0;
        private const uint Framebuffer = 0x8D40;
        private const uint RedInteger = 0x8D94;
        private const uint UnsignedInt = 0x1405;
        private const uint Rgba = 0x1908;
        private const uint UnsignedByte = 0x1401;

        private readonly GlFunctions gl;
        private readonly uint sceneProgram, overdrawProgram, checkProgram, loadTarget, checkTarget, noise;
        private readonly int sceneTime, sceneSize, drawLayer, drawTime, drawSize;
        private readonly uint[] pixels = new uint[CheckSize * CheckSize];
        private readonly uint[] expected = ExpectedPixels();
        internal string Renderer { get; }
        internal int Width { get; }
        internal int Height { get; }

        internal OpenGl(OpenGlContext context, int width, int height)
        {
            Width = width;
            Height = height;
            string version = Marshal.PtrToStringAnsi(OpenGlContext.GetString(0x1F02)) ?? "";
            Renderer = Marshal.PtrToStringAnsi(OpenGlContext.GetString(0x1F01)) ?? "";
            if (!Version.TryParse(version.Split(' ')[0], out var api) || api < new Version(3, 3) ||
                string.IsNullOrWhiteSpace(Renderer) || Renderer.Contains("GDI Generic", StringComparison.OrdinalIgnoreCase) ||
                Renderer.Contains("llvmpipe", StringComparison.OrdinalIgnoreCase) || Renderer.Contains("SwiftShader", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException($"OpenGL 3.3 hardware rendering is unavailable ({Renderer}, {version}).");

            gl = new(context);
            gl.GenVertexArrays(1, out uint array);
            gl.BindVertexArray(array);
            sceneProgram = Program(SceneShader);
            sceneTime = gl.GetUniformLocation(sceneProgram, "seconds");
            sceneSize = gl.GetUniformLocation(sceneProgram, "size");
            overdrawProgram = Program(OverdrawShader);
            drawLayer = gl.GetUniformLocation(overdrawProgram, "layer");
            drawTime = gl.GetUniformLocation(overdrawProgram, "seconds");
            drawSize = gl.GetUniformLocation(overdrawProgram, "size");
            checkProgram = Program(CheckShader);
            loadTarget = Target(Width, Height, 0x8058, Rgba, UnsignedByte);
            checkTarget = Target(CheckSize, CheckSize, 0x8236, RedInteger, UnsignedInt);

            byte[] noiseBytes = new byte[512 * 512 * 4];
            new Random(6143).NextBytes(noiseBytes);
            noise = Texture(512, 512, 0x8058, Rgba, UnsignedByte, noiseBytes);
            OpenGlContext.BlendFunc(0x0302, 0x0303); // SRC_ALPHA, ONE_MINUS_SRC_ALPHA
            OpenGlContext.Disable(0x0BD0); // Dithering
            CheckError();
        }

        internal bool RenderFrame(bool pulse, double elapsed, Func<bool> active)
        {
            gl.BindFramebuffer(Framebuffer, loadTarget);
            OpenGlContext.Viewport(0, 0, Width, Height);
            OpenGlContext.ClearColor(0, 0, 0, 1);
            OpenGlContext.Clear(0x4000);
            OpenGlContext.Disable(Blend);
            if (!pulse)
            {
                // Ray marching runs at half resolution. The blended layers then fill the full target.
                OpenGlContext.Viewport(0, 0, Width / 2, Height / 2);
                gl.UseProgram(sceneProgram);
                gl.Uniform1f(sceneTime, (float)elapsed);
                gl.Uniform2f(sceneSize, Width / 2, Height / 2);
                OpenGlContext.DrawArrays(4, 0, 3);
                OpenGlContext.Finish();
            }

            OpenGlContext.Viewport(0, 0, Width, Height);
            OpenGlContext.Enable(Blend);
            OpenGlContext.BindTexture(Texture2D, noise);
            gl.UseProgram(overdrawProgram);
            gl.Uniform1f(drawTime, (float)elapsed);
            gl.Uniform2f(drawSize, Width, Height);
            for (int layer = 0; layer < Layers; layer++)
            {
                if (!active()) { CheckError(); return false; }
                gl.Uniform1i(drawLayer, layer);
                OpenGlContext.DrawArrays(4, 0, 3);
                // Limit outstanding work so an idle request can drain the queue within a layer.
                OpenGlContext.Finish();
            }
            CheckError();
            return true;
        }

        internal bool Check()
        {
            gl.BindFramebuffer(Framebuffer, checkTarget);
            OpenGlContext.Viewport(0, 0, CheckSize, CheckSize);
            OpenGlContext.Disable(Blend);
            gl.UseProgram(checkProgram);
            OpenGlContext.DrawArrays(4, 0, 3);
            var data = GCHandle.Alloc(pixels, GCHandleType.Pinned);
            try { OpenGlContext.ReadPixels(0, 0, CheckSize, CheckSize, RedInteger, UnsignedInt, data.AddrOfPinnedObject()); }
            finally { data.Free(); }
            CheckError();
            return pixels.AsSpan().SequenceEqual(expected);
        }

        private static uint[] ExpectedPixels()
        {
            var values = new uint[CheckSize * CheckSize];
            for (int row = 0; row < CheckSize; row++)
            for (int column = 0; column < CheckSize; column++)
            {
                uint value = (uint)(column * 1973 + row * 9277 + 26699);
                for (int iteration = 0; iteration < CheckIterations; iteration++)
                {
                    value ^= value << 13;
                    value ^= value >> 17;
                    value ^= value << 5;
                    value = unchecked(value * 2654435761U + 0x9E3779B9U);
                }
                values[row * CheckSize + column] = value;
            }
            return values;
        }

        private uint Texture(int width, int height, int internalFormat, uint format, uint type, byte[]? initial = null)
        {
            OpenGlContext.GenTextures(1, out uint texture);
            OpenGlContext.BindTexture(Texture2D, texture);
            OpenGlContext.TexParameteri(Texture2D, 0x2801, 0x2600); // NEAREST, including integer targets
            OpenGlContext.TexParameteri(Texture2D, 0x2800, 0x2600);
            GCHandle data = default;
            try
            {
                if (initial is not null) data = GCHandle.Alloc(initial, GCHandleType.Pinned);
                OpenGlContext.TexImage2D(Texture2D, 0, internalFormat, width, height, 0, format, type,
                    data.IsAllocated ? data.AddrOfPinnedObject() : IntPtr.Zero);
            }
            finally { if (data.IsAllocated) data.Free(); }
            return texture;
        }

        private uint Target(int width, int height, int internalFormat, uint format, uint type)
        {
            uint texture = Texture(width, height, internalFormat, format, type);
            gl.GenFramebuffers(1, out uint target);
            gl.BindFramebuffer(Framebuffer, target);
            gl.FramebufferTexture2D(Framebuffer, ColorAttachment, Texture2D, texture, 0);
            OpenGlContext.DrawBuffer(ColorAttachment);
            OpenGlContext.ReadBuffer(ColorAttachment);
            if (gl.CheckFramebufferStatus(Framebuffer) != 0x8CD5)
                throw new InvalidOperationException("Could not create an OpenGL framebuffer for the requested load.");
            return target;
        }

        private uint Program(string fragment)
        {
            uint vertex = Compile(0x8B31, VertexShader);
            uint shader = Compile(0x8B30, fragment);
            uint program = gl.CreateProgram();
            gl.AttachShader(program, vertex);
            gl.AttachShader(program, shader);
            gl.LinkProgram(program);
            gl.GetProgramiv(program, 0x8B82, out int linked);
            gl.DeleteShader(vertex);
            gl.DeleteShader(shader);
            if (linked == 0) throw new InvalidOperationException("OpenGL shader linking failed: " + InfoLog(program, gl.GetProgramiv, gl.GetProgramInfoLog));
            return program;
        }

        private uint Compile(uint kind, string source)
        {
            uint shader = gl.CreateShader(kind);
            IntPtr text = Marshal.StringToCoTaskMemUTF8(source);
            try { gl.ShaderSource(shader, 1, ref text, IntPtr.Zero); }
            finally { Marshal.FreeCoTaskMem(text); }
            gl.CompileShader(shader);
            gl.GetShaderiv(shader, 0x8B81, out int compiled);
            if (compiled == 0) throw new InvalidOperationException("OpenGL shader compilation failed: " + InfoLog(shader, gl.GetShaderiv, gl.GetShaderInfoLog));
            return shader;
        }

        private static string InfoLog(uint id, GlFunctions.GetParameter parameter, GlFunctions.ReadLog read)
        {
            parameter(id, 0x8B84, out int size);
            if (size < 2) return "No driver diagnostics.";
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try
            {
                read(id, size, out int length, buffer);
                return Marshal.PtrToStringAnsi(buffer, length) ?? "";
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        private static void CheckError()
        {
            uint error = OpenGlContext.GetError();
            if (error != 0) throw new InvalidOperationException($"OpenGL driver error 0x{error:X4}.");
        }
    }

    private const string VertexShader = """
        #version 330
        void main() {
            vec2 xy = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2));
            gl_Position = vec4(xy * 2.0 - 1.0, 0.0, 1.0);
        }
        """;

    private const string SceneShader = """
        #version 330
        uniform float seconds;
        uniform vec2 size;
        out vec4 color;
        float distanceToScene(vec3 point) {
            vec3 repeated = mod(point + 1.4, 2.8) - 1.4;
            vec2 ring = vec2(length(repeated.xz) - 0.64, repeated.y);
            return length(ring) - 0.22;
        }
        void main() {
            vec2 pixel = (2.0 * gl_FragCoord.xy - size) / size.y;
            float orbit = seconds * 0.27;
            vec3 ray = normalize(vec3(pixel, 1.65));
            vec3 point = vec3(sin(orbit) * 2.0, cos(orbit) * 1.6, 2.0 * seconds);
            float distance = 0.0;
            float light = 0.0;
            for (int step = 0; step < 64; step++) {
                float gap = distanceToScene(point + ray * distance);
                light += exp(-abs(gap) * 9.0) * 0.035;
                if (gap < 0.003 || distance > 28.0) break;
                distance += max(0.01, gap);
            }
            color = vec4(vec3(light * 0.65, light * 0.35, light * 0.8), 1.0);
        }
        """;

    private const string OverdrawShader = """
        #version 330
        uniform float seconds;
        uniform vec2 size;
        uniform int layer;
        uniform sampler2D noiseSampler;
        out vec4 color;
        void main() {
            vec2 uv = gl_FragCoord.xy / size;
            float phase = float(layer) * 0.173 + mod(seconds, 1024.0) * 0.011;
            vec4 point = vec4(uv, uv.yx) + phase;
            for (int step = 0; step < 6; step++) {
                vec2 address = fract(uv + point.wz * 0.61 + vec2(float(step) * 0.053, phase));
                point = fract(sin(point * 4.7) + cos(point.zwxy * 3.1) * 0.63 + texture(noiseSampler, address));
                point = inversesqrt(point * point + 0.47);
            }
            color = vec4(fract(point.xyz), 0.14);
        }
        """;

    // Integer workload adapted from StressLab (MIT, Cincy Power Computers, LLC).
    // Compare every integer pixel against an independent CPU result.
    private const string CheckShader = """
        #version 330
        layout(location = 0) out uint answer;
        void main() {
            uvec2 pixel = uvec2(gl_FragCoord.xy);
            uint value = pixel.x * 1973u + pixel.y * 9277u + 26699u;
            for (int step = 0; step < 128; step++) {
                value ^= value << 13u;
                value ^= value >> 17u;
                value ^= value << 5u;
                value = value * 2654435761u + 0x9E3779B9u;
            }
            answer = value;
        }
        """;
}
