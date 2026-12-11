using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Adlink.Stress;

internal sealed class OpenGlContext : IDisposable
{
    private IntPtr window, dc, context;

    internal OpenGlContext()
    {
        window = CreateWindowExW(0, "STATIC", "ADLINK OpenGL stress", 0x80000000, 0, 0, 1, 1,
            IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (window == IntPtr.Zero) throw Win32("creating the OpenGL window");
        try
        {
            dc = GetDC(window);
            if (dc == IntPtr.Zero) throw Win32("opening the OpenGL device context");
            var descriptor = new PixelFormat
            {
                Size = (ushort)Marshal.SizeOf<PixelFormat>(), Version = 1,
                Flags = 0x00000004 | 0x00000020, // DRAW_TO_WINDOW | SUPPORT_OPENGL
                ColorBits = 32,
            };
            int pixelFormat = ChoosePixelFormat(dc, ref descriptor);
            if (pixelFormat == 0 || !SetPixelFormat(dc, pixelFormat, ref descriptor)) throw Win32("setting the OpenGL pixel format");
            context = WglCreateContext(dc);
            if (context == IntPtr.Zero || !WglMakeCurrent(dc, context)) throw Win32("creating the OpenGL context");
        }
        catch { Dispose(); throw; }
    }

    internal T Load<T>(string name) where T : Delegate
    {
        IntPtr address = WglGetProcAddress(name);
        if (address.ToInt64() is 0 or 1 or 2 or 3 or -1)
            throw new InvalidOperationException($"The OpenGL driver does not expose {name}.");
        return Marshal.GetDelegateForFunctionPointer<T>(address);
    }

    public void Dispose()
    {
        if (context != IntPtr.Zero)
        {
            WglMakeCurrent(IntPtr.Zero, IntPtr.Zero);
            WglDeleteContext(context);
            context = IntPtr.Zero;
        }
        if (dc != IntPtr.Zero) { ReleaseDC(window, dc); dc = IntPtr.Zero; }
        if (window != IntPtr.Zero) { DestroyWindow(window); window = IntPtr.Zero; }
    }

    private static Exception Win32(string operation) => new InvalidOperationException($"Failed while {operation}.", new Win32Exception());

    [StructLayout(LayoutKind.Sequential)]
    private struct PixelFormat
    {
        internal ushort Size, Version;
        internal uint Flags;
        internal byte PixelType, ColorBits, RedBits, RedShift, GreenBits, GreenShift, BlueBits, BlueShift;
        internal byte AlphaBits, AlphaShift, AccumBits, AccumRedBits, AccumGreenBits, AccumBlueBits, AccumAlphaBits;
        internal byte DepthBits, StencilBits, AuxBuffers, LayerType, Reserved;
        internal uint LayerMask, VisibleMask, DamageMask;
    }

    [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowExW(uint extendedStyle, string className, string windowName, uint style,
        int x, int y, int width, int height, IntPtr parent, IntPtr menu, IntPtr instance, IntPtr parameter);
    [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr GetDC(IntPtr window);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr window, IntPtr dc);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(IntPtr window);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern int ChoosePixelFormat(IntPtr dc, ref PixelFormat descriptor);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern bool SetPixelFormat(IntPtr dc, int format, ref PixelFormat descriptor);
    [DllImport("opengl32.dll", EntryPoint = "wglCreateContext", SetLastError = true)] private static extern IntPtr WglCreateContext(IntPtr dc);
    [DllImport("opengl32.dll", EntryPoint = "wglMakeCurrent", SetLastError = true)] private static extern bool WglMakeCurrent(IntPtr dc, IntPtr context);
    [DllImport("opengl32.dll", EntryPoint = "wglDeleteContext")] private static extern bool WglDeleteContext(IntPtr context);
    [DllImport("opengl32.dll", EntryPoint = "wglGetProcAddress", ExactSpelling = true)] private static extern IntPtr WglGetProcAddress(string name);

    [DllImport("opengl32.dll", EntryPoint = "glGetString")] internal static extern IntPtr GetString(uint name);
    [DllImport("opengl32.dll", EntryPoint = "glGetError")] internal static extern uint GetError();
    [DllImport("opengl32.dll", EntryPoint = "glDrawBuffer")] internal static extern void DrawBuffer(uint buffer);
    [DllImport("opengl32.dll", EntryPoint = "glReadBuffer")] internal static extern void ReadBuffer(uint buffer);
    [DllImport("opengl32.dll", EntryPoint = "glGenTextures")] internal static extern void GenTextures(int count, out uint texture);
    [DllImport("opengl32.dll", EntryPoint = "glBindTexture")] internal static extern void BindTexture(uint target, uint texture);
    [DllImport("opengl32.dll", EntryPoint = "glTexParameteri")] internal static extern void TexParameteri(uint target, uint name, int value);
    [DllImport("opengl32.dll", EntryPoint = "glTexImage2D")]
    internal static extern void TexImage2D(uint target, int level, int internalFormat, int width, int height, int border, uint format, uint type, IntPtr data);
    [DllImport("opengl32.dll", EntryPoint = "glViewport")] internal static extern void Viewport(int x, int y, int width, int height);
    [DllImport("opengl32.dll", EntryPoint = "glDrawArrays")] internal static extern void DrawArrays(uint mode, int first, int count);
    [DllImport("opengl32.dll", EntryPoint = "glFinish")] internal static extern void Finish();
    [DllImport("opengl32.dll", EntryPoint = "glClear")] internal static extern void Clear(uint mask);
    [DllImport("opengl32.dll", EntryPoint = "glClearColor")] internal static extern void ClearColor(float red, float green, float blue, float alpha);
    [DllImport("opengl32.dll", EntryPoint = "glEnable")] internal static extern void Enable(uint feature);
    [DllImport("opengl32.dll", EntryPoint = "glDisable")] internal static extern void Disable(uint feature);
    [DllImport("opengl32.dll", EntryPoint = "glBlendFunc")] internal static extern void BlendFunc(uint source, uint destination);
    [DllImport("opengl32.dll", EntryPoint = "glReadPixels")]
    internal static extern void ReadPixels(int x, int y, int width, int height, uint format, uint type, IntPtr data);
}

internal sealed class GlFunctions(OpenGlContext context)
{
    internal delegate void GenerateNames(int count, out uint name);
    internal delegate void ObjectAction(uint id);
    internal delegate uint NewProgram();
    internal delegate uint EnumQuery(uint name);
    internal delegate void GetParameter(uint id, uint parameter, out int value);
    internal delegate void ReadLog(uint id, int size, out int length, IntPtr text);
    internal delegate int UniformLocation(uint program, string name);
    internal delegate void SetShaderSource(uint id, int count, ref IntPtr source, IntPtr lengths);
    internal delegate void ObjectPairAction(uint first, uint second);
    internal delegate void AttachTexture(uint target, uint attachment, uint textureTarget, uint texture, int level);
    internal delegate void SetUniformInt(int location, int value);
    internal delegate void SetUniformFloat(int location, float value);
    internal delegate void SetUniformPair(int location, float x, float y);

    internal readonly GenerateNames GenVertexArrays = context.Load<GenerateNames>("glGenVertexArrays");
    internal readonly ObjectAction BindVertexArray = context.Load<ObjectAction>("glBindVertexArray");
    internal readonly GenerateNames GenFramebuffers = context.Load<GenerateNames>("glGenFramebuffers");
    internal readonly ObjectPairAction BindFramebuffer = context.Load<ObjectPairAction>("glBindFramebuffer");
    internal readonly AttachTexture FramebufferTexture2D = context.Load<AttachTexture>("glFramebufferTexture2D");
    internal readonly EnumQuery CheckFramebufferStatus = context.Load<EnumQuery>("glCheckFramebufferStatus");
    internal readonly NewProgram CreateProgram = context.Load<NewProgram>("glCreateProgram");
    internal readonly EnumQuery CreateShader = context.Load<EnumQuery>("glCreateShader");
    internal readonly SetShaderSource ShaderSource = context.Load<SetShaderSource>("glShaderSource");
    internal readonly ObjectAction CompileShader = context.Load<ObjectAction>("glCompileShader");
    internal readonly GetParameter GetShaderiv = context.Load<GetParameter>("glGetShaderiv");
    internal readonly ReadLog GetShaderInfoLog = context.Load<ReadLog>("glGetShaderInfoLog");
    internal readonly ObjectPairAction AttachShader = context.Load<ObjectPairAction>("glAttachShader");
    internal readonly ObjectAction DeleteShader = context.Load<ObjectAction>("glDeleteShader");
    internal readonly ObjectAction LinkProgram = context.Load<ObjectAction>("glLinkProgram");
    internal readonly GetParameter GetProgramiv = context.Load<GetParameter>("glGetProgramiv");
    internal readonly ReadLog GetProgramInfoLog = context.Load<ReadLog>("glGetProgramInfoLog");
    internal readonly ObjectAction UseProgram = context.Load<ObjectAction>("glUseProgram");
    internal readonly UniformLocation GetUniformLocation = context.Load<UniformLocation>("glGetUniformLocation");
    internal readonly SetUniformInt Uniform1i = context.Load<SetUniformInt>("glUniform1i");
    internal readonly SetUniformFloat Uniform1f = context.Load<SetUniformFloat>("glUniform1f");
    internal readonly SetUniformPair Uniform2f = context.Load<SetUniformPair>("glUniform2f");
}