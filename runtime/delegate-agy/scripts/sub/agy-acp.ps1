# agy-acp.ps1
# 부계정 채팅용 ACP(Agent Client Protocol) 호스트 · 파이프 턴 클라이언트 · 순수 헬퍼.
# dot-source 해서 쓴다: `. (Join-Path $PSScriptRoot "agy-acp.ps1")`
#
# 구조:
#   - 슬롯 워처 본체 프로세스가 Start-AgyAcpHost 로 [AgyAcpHostV1] 을 띄워 named pipe 서버와
#     `agy acp` 자식 프로세스(Job Object: KILL_ON_JOB_CLOSE)를 소유한다.
#   - 턴마다 실행되는 작업자 프로세스가 Invoke-AgyAcpTurn 으로 파이프에 연결해 턴을 실행한다.

$script:AgyAcpScriptDir = $PSScriptRoot
$script:AgyAcpEndTurnMaxErrorChars = 600
$script:AgyAcpDefaultMaxConcurrent = 3
$script:AgyAcpDefaultMaxDelegate   = 2

function Ensure-AgyAcpTypesLoaded {
    if ("AgyAcpHostV1" -as [type]) { return }
    Add-Type -ReferencedAssemblies @("System.Web.Extensions", "System.Core") -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Microsoft.Win32.SafeHandles;

public static class AgyAcpJsonV1 {
    public static JavaScriptSerializer CreateSerializer() {
        JavaScriptSerializer ser = new JavaScriptSerializer();
        ser.MaxJsonLength = int.MaxValue;
        ser.RecursionLimit = 100;
        return ser;
    }

    public static string Serialize(object obj) {
        return CreateSerializer().Serialize(obj);
    }

    public static object Deserialize(string json) {
        if (string.IsNullOrEmpty(json)) return null;
        return CreateSerializer().DeserializeObject(json);
    }

    public static string BuildTurnRequest(
        string taskId,
        string sessionId,
        string cwd,
        string[] models,
        string prompt,
        string[] imageMimeTypes,
        string[] imageBase64Data
    ) {
        return BuildTurnRequest(taskId, sessionId, cwd, models, prompt, imageMimeTypes, imageBase64Data, "chat");
    }

    public static string BuildTurnRequest(
        string taskId,
        string sessionId,
        string cwd,
        string[] models,
        string prompt,
        string[] imageMimeTypes,
        string[] imageBase64Data,
        string origin
    ) {
        return BuildTurnRequest(taskId, sessionId, cwd, models, prompt, imageMimeTypes, imageBase64Data, origin, "");
    }

    public static string BuildTurnRequest(
        string taskId,
        string sessionId,
        string cwd,
        string[] models,
        string prompt,
        string[] imageMimeTypes,
        string[] imageBase64Data,
        string origin,
        string resumeContext
    ) {
        Dictionary<string, object> req = new Dictionary<string, object>();
        req["op"] = "turn";
        req["task_id"] = taskId ?? "";
        req["session_id"] = sessionId ?? "";
        req["cwd"] = cwd ?? "";
        req["models"] = models ?? new string[0];
        req["prompt"] = prompt ?? "";
        req["origin"] = AgyAcpConcurrencyGateV1.NormalizeOrigin(origin);
        req["resume_context"] = resumeContext ?? "";

        List<object> imgs = new List<object>();
        if (imageMimeTypes != null && imageBase64Data != null) {
            int count = Math.Min(imageMimeTypes.Length, imageBase64Data.Length);
            for (int i = 0; i < count; i++) {
                Dictionary<string, object> blk = new Dictionary<string, object>();
                blk["type"] = "image";
                blk["mimeType"] = imageMimeTypes[i] ?? "image/png";
                blk["data"] = imageBase64Data[i] ?? "";
                imgs.Add(blk);
            }
        }
        req["images"] = imgs.ToArray();
        return Serialize(req);
    }

    public static string ComposePromptText(string prompt, string resumeContext, bool sessionRenewed) {
        string basePrompt = prompt ?? "";
        if (!sessionRenewed || string.IsNullOrEmpty(resumeContext)) {
            return basePrompt;
        }
        if (resumeContext.EndsWith("\n", StringComparison.Ordinal)) {
            return resumeContext + basePrompt;
        }
        return resumeContext + "\r\n\r\n" + basePrompt;
    }

    public static string BuildCancelRequest() {
        return "{\"op\":\"cancel\"}";
    }
}

public static class AgyAcpNativeV1 {
    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct IO_COUNTERS {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateJobObjectW(IntPtr lpJobAttributes, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetInformationJobObject(
        IntPtr hJob,
        int infoClass,
        ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info,
        uint cbInfoLength
    );

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool TerminateJobObject(IntPtr hJob, uint uExitCode);

    [StructLayout(LayoutKind.Sequential)]
    public struct SECURITY_ATTRIBUTES {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        [MarshalAs(UnmanagedType.Bool)]
        public bool bInheritHandle;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateNamedPipeW(
        string lpName,
        uint dwOpenMode,
        uint dwPipeMode,
        uint nMaxInstances,
        uint nOutBufferSize,
        uint nInBufferSize,
        uint nDefaultTimeOut,
        ref SECURITY_ATTRIBUTES lpSecurityAttributes
    );

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetNamedPipeServerProcessId(
        SafeHandle Pipe,
        out uint ServerProcessId
    );

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(
        uint dwDesiredAccess,
        [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle,
        uint dwProcessId
    );

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool OpenProcessToken(
        IntPtr ProcessHandle,
        uint DesiredAccess,
        out IntPtr TokenHandle
    );

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    public static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

    public const int JobObjectExtendedLimitInformation = 9;
    public const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;

    public const uint PIPE_ACCESS_DUPLEX = 0x00000003;
    public const uint FILE_FLAG_OVERLAPPED = 0x40000000;
    public const uint FILE_FLAG_FIRST_PIPE_INSTANCE = 0x00080000;

    public const uint PIPE_TYPE_BYTE = 0x00000000;
    public const uint PIPE_READMODE_BYTE = 0x00000000;
    public const uint PIPE_WAIT = 0x00000000;
    public const uint PIPE_REJECT_REMOTE_CLIENTS = 0x00000008;
    public const uint PIPE_UNLIMITED_INSTANCES = 255;

    public const int ERROR_ACCESS_DENIED = 5;
    public const int ERROR_ALREADY_EXISTS = 183;
    public const int ERROR_PIPE_BUSY = 231;

    public const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    public const uint TOKEN_QUERY = 0x0008;
}

public sealed class AgyAcpPipeOwnerMismatchException : UnauthorizedAccessException {
    public AgyAcpPipeOwnerMismatchException(string message) : base(message) { }
}

public static class AgyAcpPipeSecurity {
    public static string GetCurrentUserSid() {
        using (WindowsIdentity ident = WindowsIdentity.GetCurrent()) {
            return (ident != null && ident.User != null) ? ident.User.Value : null;
        }
    }

    public static PipeSecurity CreateServerPipeSecurity() {
        PipeSecurity ps = new PipeSecurity();
        ps.SetAccessRuleProtection(true, false);

        SecurityIdentifier currentUser;
        using (WindowsIdentity ident = WindowsIdentity.GetCurrent()) {
            currentUser = (ident != null) ? ident.User : null;
        }
        if (currentUser == null) {
            throw new InvalidOperationException("Current Windows user SID is unavailable.");
        }

        // GENERIC_READ | GENERIC_WRITE 에 대응하는 파이프 권한 (ReadWrite + CreateNewInstance + Synchronize)
        PipeAccessRights userRights =
            PipeAccessRights.ReadWrite |
            PipeAccessRights.CreateNewInstance |
            PipeAccessRights.Synchronize;
        ps.AddAccessRule(new PipeAccessRule(currentUser, userRights, AccessControlType.Allow));

        // 네트워크 로그온(S-1-5-2) 명시 거부
        SecurityIdentifier networkSid = new SecurityIdentifier(WellKnownSidType.NetworkSid, null);
        ps.AddAccessRule(new PipeAccessRule(networkSid, PipeAccessRights.FullControl, AccessControlType.Deny));

        return ps;
    }

    public static byte[] BuildServerSecurityDescriptorBinary() {
        return CreateServerPipeSecurity().GetSecurityDescriptorBinaryForm();
    }

    public static string GetServerOwnerSid(SafeHandle pipeHandle) {
        string sid;
        string err;
        return TryGetServerOwnerSid(pipeHandle, out sid, out err) ? sid : null;
    }

    public static bool TryGetServerOwnerSid(SafeHandle pipeHandle, out string ownerSid, out string errorDetail) {
        ownerSid = null;
        errorDetail = null;
        if (pipeHandle == null || pipeHandle.IsInvalid || pipeHandle.IsClosed) {
            errorDetail = "pipe handle is invalid";
            return false;
        }

        uint serverPid;
        try {
            if (!AgyAcpNativeV1.GetNamedPipeServerProcessId(pipeHandle, out serverPid)) {
                int err = Marshal.GetLastWin32Error();
                errorDetail = "GetNamedPipeServerProcessId failed (Win32=" + err + ")";
                return false;
            }
        } catch (Exception ex) {
            errorDetail = "GetNamedPipeServerProcessId exception: " + ex.Message;
            return false;
        }

        return TryGetProcessOwnerSid(serverPid, out ownerSid, out errorDetail);
    }

    public static bool TryGetProcessOwnerSid(uint processId, out string ownerSid, out string errorDetail) {
        ownerSid = null;
        errorDetail = null;
        if (processId == 0) {
            errorDetail = "invalid server PID 0";
            return false;
        }

        IntPtr hProcess = IntPtr.Zero;
        IntPtr hToken = IntPtr.Zero;
        try {
            hProcess = AgyAcpNativeV1.OpenProcess(
                AgyAcpNativeV1.PROCESS_QUERY_LIMITED_INFORMATION,
                false,
                processId
            );
            if (hProcess == IntPtr.Zero || hProcess == AgyAcpNativeV1.INVALID_HANDLE_VALUE) {
                int err = Marshal.GetLastWin32Error();
                hProcess = IntPtr.Zero;
                errorDetail = "OpenProcess failed (PID=" + processId + ", Win32=" + err + ")";
                return false;
            }

            if (!AgyAcpNativeV1.OpenProcessToken(hProcess, AgyAcpNativeV1.TOKEN_QUERY, out hToken)
                || hToken == IntPtr.Zero
                || hToken == AgyAcpNativeV1.INVALID_HANDLE_VALUE) {
                int err = Marshal.GetLastWin32Error();
                hToken = IntPtr.Zero;
                errorDetail = "OpenProcessToken failed (PID=" + processId + ", Win32=" + err + ")";
                return false;
            }

            using (WindowsIdentity ident = new WindowsIdentity(hToken)) {
                SecurityIdentifier user = ident.User;
                if (user == null) {
                    errorDetail = "WindowsIdentity.User is null (PID=" + processId + ")";
                    return false;
                }
                ownerSid = user.Value;
                return true;
            }
        } catch (Exception ex) {
            errorDetail = "GetProcessOwnerSid exception: " + ex.Message;
            return false;
        } finally {
            if (hToken != IntPtr.Zero && hToken != AgyAcpNativeV1.INVALID_HANDLE_VALUE) {
                try { AgyAcpNativeV1.CloseHandle(hToken); } catch { }
            }
            if (hProcess != IntPtr.Zero && hProcess != AgyAcpNativeV1.INVALID_HANDLE_VALUE) {
                try { AgyAcpNativeV1.CloseHandle(hProcess); } catch { }
            }
        }
    }
}

public sealed class AgyAcpPipeClientV1 : IDisposable {
    private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);
    private readonly object _writeLock = new object();
    private NamedPipeClientStream _pipe;
    private StreamReader _reader;
    private Task<string> _pendingRead;
    private int _disposed;

    public void Connect(string pipeName, int timeoutMs) {
        Connect(pipeName, timeoutMs, null);
    }

    public void Connect(string pipeName, int timeoutMs, string expectedServerSid) {
        if (string.IsNullOrEmpty(pipeName)) {
            throw new ArgumentException("pipeName is required");
        }
        string expected = string.IsNullOrWhiteSpace(expectedServerSid)
            ? AgyAcpPipeSecurity.GetCurrentUserSid()
            : expectedServerSid.Trim();
        if (string.IsNullOrEmpty(expected)) {
            throw new AgyAcpPipeOwnerMismatchException("expected server SID is unavailable");
        }

        NamedPipeClientStream pipe = new NamedPipeClientStream(
            ".",
            pipeName,
            PipeDirection.InOut,
            PipeOptions.Asynchronous,
            TokenImpersonationLevel.Identification
        );
        try {
            pipe.Connect(timeoutMs);

            string actualSid;
            string sidErr;
            if (!AgyAcpPipeSecurity.TryGetServerOwnerSid(pipe.SafePipeHandle, out actualSid, out sidErr)
                || string.IsNullOrEmpty(actualSid)) {
                throw new AgyAcpPipeOwnerMismatchException(
                    string.IsNullOrEmpty(sidErr) ? "failed to resolve server owner SID" : sidErr
                );
            }
            if (!string.Equals(actualSid, expected, StringComparison.OrdinalIgnoreCase)) {
                throw new AgyAcpPipeOwnerMismatchException("server owner SID mismatch");
            }

            _pipe = pipe;
            _reader = new StreamReader(_pipe, Utf8NoBom, false, 4096, true);
        } catch {
            try { pipe.Dispose(); } catch { }
            throw;
        }
    }

    public void SendLine(string jsonLine) {
        if (_pipe == null || Volatile.Read(ref _disposed) != 0) {
            throw new ObjectDisposedException("AgyAcpPipeClientV1");
        }
        byte[] bytes = Utf8NoBom.GetBytes((jsonLine ?? "") + "\n");
        lock (_writeLock) {
            _pipe.Write(bytes, 0, bytes.Length);
            _pipe.Flush();
        }
    }

    public bool TryReadLine(int waitMs, out string line, out bool eof) {
        line = null;
        eof = false;
        if (_reader == null || Volatile.Read(ref _disposed) != 0) {
            eof = true;
            return false;
        }
        try {
            if (_pendingRead == null) {
                _pendingRead = _reader.ReadLineAsync();
            }
            if (!_pendingRead.Wait(waitMs)) {
                return false;
            }
            string res = _pendingRead.Result;
            _pendingRead = null;
            if (res == null) {
                eof = true;
                return false;
            }
            if (res.Length > 0 && res[0] == '\uFEFF') {
                res = res.Substring(1);
            }
            line = res;
            return true;
        } catch {
            _pendingRead = null;
            eof = true;
            return false;
        }
    }

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Task<string> pending = _pendingRead;
        if (pending != null) {
            try {
                pending.ContinueWith(delegate(Task<string> t) {
                    Exception ignored = t.Exception;
                }, TaskContinuationOptions.OnlyOnFaulted);
            } catch { }
        }
        try { if (_reader != null) _reader.Dispose(); } catch { }
        try { if (_pipe != null) _pipe.Dispose(); } catch { }
    }
}

public sealed class AgyAcpConcurrencyGateV1 {
    public const int DefaultMaxTotal = 3;
    public const int DefaultMaxDelegate = 2;

    private readonly object _lock = new object();
    private readonly int _maxTotal;
    private readonly int _maxDelegate;
    private int _activeChat;
    private int _activeDelegate;

    public AgyAcpConcurrencyGateV1() : this(DefaultMaxTotal, DefaultMaxDelegate) { }

    public AgyAcpConcurrencyGateV1(int maxTotal, int maxDelegate) {
        _maxTotal = maxTotal > 0 ? maxTotal : DefaultMaxTotal;
        _maxDelegate = maxDelegate >= 0 ? maxDelegate : DefaultMaxDelegate;
        if (_maxDelegate > _maxTotal) {
            _maxDelegate = _maxTotal;
        }
    }

    public int MaxTotal { get { return _maxTotal; } }
    public int MaxDelegate { get { return _maxDelegate; } }

    public int ActiveTotal {
        get { lock (_lock) { return _activeChat + _activeDelegate; } }
    }

    public int ActiveChat {
        get { lock (_lock) { return _activeChat; } }
    }

    public int ActiveDelegate {
        get { lock (_lock) { return _activeDelegate; } }
    }

    public static string NormalizeOrigin(string origin) {
        if (!string.IsNullOrWhiteSpace(origin)
            && string.Equals(origin.Trim(), "delegate", StringComparison.OrdinalIgnoreCase)) {
            return "delegate";
        }
        return "chat";
    }

    public bool TryAcquire(string origin, out string normalizedOrigin, out string rejectReason) {
        normalizedOrigin = NormalizeOrigin(origin);
        rejectReason = null;
        lock (_lock) {
            int total = _activeChat + _activeDelegate;
            if (total >= _maxTotal) {
                rejectReason = string.Format(
                    CultureInfo.InvariantCulture,
                    "acp host busy (total {0}/{1}, delegate {2}/{3})",
                    total,
                    _maxTotal,
                    _activeDelegate,
                    _maxDelegate
                );
                return false;
            }
            if (string.Equals(normalizedOrigin, "delegate", StringComparison.Ordinal)) {
                if (_activeDelegate >= _maxDelegate) {
                    rejectReason = string.Format(
                        CultureInfo.InvariantCulture,
                        "acp host busy (delegate {0}/{1}, total {2}/{3})",
                        _activeDelegate,
                        _maxDelegate,
                        total,
                        _maxTotal
                    );
                    return false;
                }
                _activeDelegate++;
            } else {
                _activeChat++;
            }
            return true;
        }
    }

    public void Release(string normalizedOrigin) {
        lock (_lock) {
            if (string.Equals(normalizedOrigin, "delegate", StringComparison.Ordinal)) {
                if (_activeDelegate > 0) _activeDelegate--;
            } else {
                if (_activeChat > 0) _activeChat--;
            }
        }
    }
}

public sealed class AgyAcpHostV1 : IDisposable {
    public const int DefaultMaxConcurrentTurns = AgyAcpConcurrencyGateV1.DefaultMaxTotal;
    public const int DefaultMaxDelegateTurns = AgyAcpConcurrencyGateV1.DefaultMaxDelegate;
    public const int ErrorCodeHostBusy = -32002;

    private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);

    private readonly string _pipeName;
    private readonly string _filePath;
    private readonly string _arguments;
    private readonly string _workingDirectory;
    private readonly string _logPath;
    private readonly int _idleMinutes;
    private readonly int _cancelGraceSec;
    private readonly AgyAcpConcurrencyGateV1 _concurrencyGate;

    private readonly object _logLock = new object();
    private readonly object _commandsWriteLock = new object();
    private readonly object _listenLock = new object();
    private readonly object _childStartLock = new object();
    private readonly object _stateLock = new object();
    private readonly ManualResetEvent _stopEvent = new ManualResetEvent(false);

    private string _commandsFilePath = "";
    private string _slotId = "";
    private string _agyVersion = "";
    private bool _skipPermissions;
    private string _lastCommandsJson;

    private NamedPipeServerStream _listenPipe;
    private Thread _acceptThread;
    private Thread _idleThread;
    private ChildInstance _child;
    private readonly Dictionary<string, ActiveTurn> _activeTurnsBySession = new Dictionary<string, ActiveTurn>(StringComparer.Ordinal);
    private readonly List<ActiveTurn> _allActiveTurns = new List<ActiveTurn>();
    private readonly Dictionary<string, SessionUsage> _lastUsageBySession = new Dictionary<string, SessionUsage>(StringComparer.Ordinal);

    private DateTime _lastActivityUtc = DateTime.UtcNow;
    private int _disposed;
    private int _resetEpoch;
    private volatile bool _isRunning;
    private volatile string _lastError = "";
    private string _lastChildStderrTail = "";
    private int _clientSeq;

    private sealed class SessionUsage {
        public bool HasUsed;
        public long Used;
        public bool HasSize;
        public long Size;
    }

    private sealed class PendingRpc {
        public readonly ManualResetEventSlim Done = new ManualResetEventSlim(false);
        public object Result;
        public bool HasError;
        public bool IsRpcError;
        public int ErrorCode;
        public string ErrorMessage;
    }

    private sealed class ChildInstance {
        public Process Process;
        public int Pid;
        public IntPtr JobHandle;
        public bool Initialized;
        public int Killed;
        public readonly object StdinLock = new object();
        public readonly object RpcLock = new object();
        public readonly Dictionary<string, PendingRpc> PendingRpcs = new Dictionary<string, PendingRpc>(StringComparer.Ordinal);
        public readonly Dictionary<string, DateTime> Sessions = new Dictionary<string, DateTime>(StringComparer.Ordinal);
        public int NextRpcId;
        public Thread StdoutThread;
        public Thread StderrThread;
        private readonly object _stderrLock = new object();
        private readonly Queue<string> _stderrRing = new Queue<string>();
        private const int MaxStderrLines = 20;

        public void AppendStderrLine(string clippedLine) {
            if (string.IsNullOrEmpty(clippedLine)) return;
            lock (_stderrLock) {
                _stderrRing.Enqueue(clippedLine);
                while (_stderrRing.Count > MaxStderrLines) {
                    _stderrRing.Dequeue();
                }
            }
        }

        public string GetStderrTail() {
            lock (_stderrLock) {
                if (_stderrRing.Count == 0) return "";
                return string.Join("\n", _stderrRing.ToArray());
            }
        }

        public bool IsAlive {
            get {
                if (Volatile.Read(ref Killed) != 0) return false;
                Process p = Process;
                if (p == null) return false;
                try { return !p.HasExited; } catch { return false; }
            }
        }
    }

    private sealed class ActiveTurn {
        public readonly object Lock = new object();
        public readonly AutoResetEvent WakeEvent = new AutoResetEvent(false);
        public readonly StringBuilder TextBuffer = new StringBuilder();
        public readonly Queue<string> OutboundQueue = new Queue<string>();
        public readonly Dictionary<string, int> UpdateKindCounts = new Dictionary<string, int>(StringComparer.Ordinal);
        public NamedPipeServerStream Pipe;
        public string TaskId;
        public string BoundSessionId;
        public bool AcceptingPromptOutput;
        public bool CancelRequested;
        public string CancelReason;
        public bool CancelSent;
        public DateTime CancelDeadlineUtc;
        public bool Aborted;
        public string AbortMessage;
        public bool PipeBroken;

        public void RecordUpdateKind(string kind) {
            if (string.IsNullOrEmpty(kind)) return;
            lock (Lock) {
                int cur;
                UpdateKindCounts.TryGetValue(kind, out cur);
                UpdateKindCounts[kind] = cur + 1;
            }
        }

        public string FormatUpdateKindSummary() {
            lock (Lock) {
                if (UpdateKindCounts.Count == 0) return "(none)";
                List<string> keys = new List<string>(UpdateKindCounts.Keys);
                keys.Sort(StringComparer.Ordinal);
                StringBuilder sb = new StringBuilder();
                for (int i = 0; i < keys.Count; i++) {
                    if (i > 0) sb.Append(' ');
                    sb.Append(keys[i]);
                    sb.Append('=');
                    sb.Append(UpdateKindCounts[keys[i]].ToString(CultureInfo.InvariantCulture));
                }
                return sb.ToString();
            }
        }

        public void AppendText(string text) {
            if (string.IsNullOrEmpty(text)) return;
            lock (Lock) {
                TextBuffer.Append(text);
            }
        }

        public string GetText() {
            lock (Lock) {
                return TextBuffer.ToString();
            }
        }

        public void EnqueueOutbound(string jsonLine) {
            lock (Lock) {
                OutboundQueue.Enqueue(jsonLine);
            }
            try { WakeEvent.Set(); } catch { }
        }

        public string[] DrainOutbound() {
            lock (Lock) {
                if (OutboundQueue.Count == 0) return null;
                string[] items = OutboundQueue.ToArray();
                OutboundQueue.Clear();
                return items;
            }
        }

        public void RequestCancel(string reason) {
            lock (Lock) {
                if (!CancelRequested) {
                    CancelRequested = true;
                    CancelReason = reason;
                }
            }
            try { WakeEvent.Set(); } catch { }
        }

        public void Abort(string message) {
            lock (Lock) {
                Aborted = true;
                AbortMessage = message;
            }
            try { WakeEvent.Set(); } catch { }
        }
    }

    private sealed class AsyncPipeLineReader {
        private readonly NamedPipeServerStream _pipe;
        private readonly byte[] _buf = new byte[4096];
        private readonly MemoryStream _lineBuf = new MemoryStream();
        private readonly object _qLock = new object();
        private readonly Queue<string> _lines = new Queue<string>();
        private readonly AutoResetEvent _arrived = new AutoResetEvent(false);
        private Action<string> _onLine;
        private Action _onEof;
        private bool _eof;
        private int _stopped;

        public AsyncPipeLineReader(NamedPipeServerStream pipe) {
            _pipe = pipe;
        }

        public void Start() {
            BeginNextRead();
        }

        public bool TryReadInitialLine(int timeoutMs, out string line) {
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (true) {
                lock (_qLock) {
                    if (_lines.Count > 0) {
                        line = _lines.Dequeue();
                        return true;
                    }
                    if (_eof) {
                        line = null;
                        return false;
                    }
                }
                int remain = (int)(deadline - DateTime.UtcNow).TotalMilliseconds;
                if (remain <= 0) {
                    line = null;
                    return false;
                }
                _arrived.WaitOne(Math.Min(remain, 100));
            }
        }

        public void AttachCallbacks(Action<string> onLine, Action onEof) {
            string[] buffered = null;
            bool alreadyEof = false;
            lock (_qLock) {
                _onLine = onLine;
                _onEof = onEof;
                if (_lines.Count > 0) {
                    buffered = _lines.ToArray();
                    _lines.Clear();
                }
                alreadyEof = _eof;
            }
            if (buffered != null && onLine != null) {
                for (int i = 0; i < buffered.Length; i++) {
                    try { onLine(buffered[i]); } catch { }
                }
            }
            if (alreadyEof && onEof != null) {
                try { onEof(); } catch { }
            }
        }

        public void Stop() {
            if (Interlocked.Exchange(ref _stopped, 1) != 0) return;
            try { _arrived.Set(); } catch { }
        }

        public void Dispose() {
            Stop();
            try { _arrived.Close(); } catch { }
            try { _lineBuf.Dispose(); } catch { }
        }

        private void BeginNextRead() {
            if (Volatile.Read(ref _stopped) != 0) return;
            try {
                _pipe.BeginRead(_buf, 0, _buf.Length, OnReadComplete, null);
            } catch {
                SignalEof();
            }
        }

        private void OnReadComplete(IAsyncResult ar) {
            try {
                int n = _pipe.EndRead(ar);
                if (n <= 0) {
                    SignalEof();
                    return;
                }
                for (int i = 0; i < n; i++) {
                    byte b = _buf[i];
                    if (b == (byte)'\n') {
                        byte[] raw = _lineBuf.ToArray();
                        _lineBuf.SetLength(0);
                        int len = raw.Length;
                        if (len > 0 && raw[len - 1] == (byte)'\r') {
                            len--;
                        }
                        string text = Utf8NoBom.GetString(raw, 0, len);
                        if (text.Length > 0 && text[0] == '\uFEFF') {
                            text = text.Substring(1);
                        }
                        DeliverLine(text);
                    } else {
                        _lineBuf.WriteByte(b);
                    }
                }
                BeginNextRead();
            } catch {
                SignalEof();
            }
        }

        private void DeliverLine(string line) {
            Action<string> cb = null;
            lock (_qLock) {
                cb = _onLine;
                if (cb == null) {
                    _lines.Enqueue(line);
                }
            }
            if (cb != null) {
                try { cb(line); } catch { }
            } else {
                try { _arrived.Set(); } catch { }
            }
        }

        private void SignalEof() {
            Action cb = null;
            lock (_qLock) {
                if (_eof) return;
                _eof = true;
                cb = _onEof;
            }
            try { _arrived.Set(); } catch { }
            if (cb != null) {
                try { cb(); } catch { }
            }
        }
    }

    public AgyAcpHostV1(
        string pipeName,
        string filePath,
        string arguments,
        string workingDirectory,
        string logPath,
        int idleMinutes,
        int cancelGraceSec
    ) : this(
        pipeName,
        filePath,
        arguments,
        workingDirectory,
        logPath,
        idleMinutes,
        cancelGraceSec,
        DefaultMaxConcurrentTurns,
        DefaultMaxDelegateTurns
    ) { }

    public AgyAcpHostV1(
        string pipeName,
        string filePath,
        string arguments,
        string workingDirectory,
        string logPath,
        int idleMinutes,
        int cancelGraceSec,
        int maxConcurrentTurns,
        int maxDelegateTurns
    ) {
        if (string.IsNullOrEmpty(pipeName)) throw new ArgumentException("PipeName is required");
        if (string.IsNullOrEmpty(filePath)) throw new ArgumentException("FilePath is required");
        _pipeName = pipeName;
        _filePath = filePath;
        _arguments = arguments ?? "";
        _workingDirectory = workingDirectory ?? "";
        _logPath = logPath ?? "";
        _idleMinutes = idleMinutes < 0 ? 0 : idleMinutes;
        _cancelGraceSec = cancelGraceSec <= 0 ? 10 : cancelGraceSec;
        _concurrencyGate = new AgyAcpConcurrencyGateV1(maxConcurrentTurns, maxDelegateTurns);
    }

    public int MaxConcurrentTurns { get { return _concurrencyGate.MaxTotal; } }
    public int MaxDelegateTurns { get { return _concurrencyGate.MaxDelegate; } }
    public int ActiveTurnCount { get { return _concurrencyGate.ActiveTotal; } }
    public int ActiveDelegateTurnCount { get { return _concurrencyGate.ActiveDelegate; } }

    public string CommandsFilePath {
        get { return _commandsFilePath; }
        set { _commandsFilePath = value ?? ""; }
    }

    public string SlotId {
        get { return _slotId; }
        set { _slotId = value ?? ""; }
    }

    public string AgyVersion {
        get { return _agyVersion; }
        set { _agyVersion = value ?? ""; }
    }

    public bool SkipPermissions {
        get { return _skipPermissions; }
        set { _skipPermissions = value; }
    }

    public string Arguments {
        get { return _arguments; }
    }

    public bool IsRunning {
        get { return _isRunning && Volatile.Read(ref _disposed) == 0; }
    }

    public string LastError {
        get { return _lastError ?? ""; }
    }

    public int ChildPid {
        get {
            lock (_stateLock) {
                if (_child != null && _child.IsAlive) return _child.Pid;
                return 0;
            }
        }
    }

    public void Start() {
        // 첫 파이프 인스턴스를 동기적으로 열어 Start 반환 즉시 클라이언트 연결이 가능하게 한다.
        // FILE_FLAG_FIRST_PIPE_INSTANCE 로 이미 선점된 파이프 이름에는 열지 않는다.
        int win32Err;
        NamedPipeServerStream firstPipe = TryCreateListeningPipe(true, out win32Err);
        if (firstPipe == null) {
            _isRunning = false;
            if (win32Err == AgyAcpNativeV1.ERROR_ACCESS_DENIED
                || win32Err == AgyAcpNativeV1.ERROR_PIPE_BUSY
                || win32Err == AgyAcpNativeV1.ERROR_ALREADY_EXISTS) {
                SetError("파이프 이름이 이미 사용 중입니다(다른 프로세스가 선점했을 수 있음) (Win32=" + win32Err + ")");
            } else {
                SetError("ACP 파이프 생성에 실패했습니다 (Win32=" + win32Err + ")");
            }
            return;
        }

        lock (_listenLock) {
            _listenPipe = firstPipe;
        }
        _isRunning = true;

        _acceptThread = new Thread(AcceptLoop);
        _acceptThread.IsBackground = true;
        _acceptThread.Name = "AgyAcpAccept";
        _acceptThread.Start();

        _idleThread = new Thread(IdleLoop);
        _idleThread.IsBackground = true;
        _idleThread.Name = "AgyAcpIdle";
        _idleThread.Start();

        Log("ACP host started on pipe=" + _pipeName + " skipPermissions=" + (_skipPermissions ? "true" : "false"));
    }

    private NamedPipeServerStream CreateListeningPipe(bool firstInstance) {
        int win32Err;
        NamedPipeServerStream pipe = TryCreateListeningPipe(firstInstance, out win32Err);
        if (pipe == null) {
            throw new Win32Exception(win32Err);
        }
        return pipe;
    }

    private NamedPipeServerStream TryCreateListeningPipe(bool firstInstance, out int win32Err) {
        win32Err = 0;
        byte[] sdBytes = AgyAcpPipeSecurity.BuildServerSecurityDescriptorBinary();
        GCHandle sdPin = GCHandle.Alloc(sdBytes, GCHandleType.Pinned);
        IntPtr rawHandle = IntPtr.Zero;
        try {
            AgyAcpNativeV1.SECURITY_ATTRIBUTES sa = new AgyAcpNativeV1.SECURITY_ATTRIBUTES();
            sa.nLength = Marshal.SizeOf(typeof(AgyAcpNativeV1.SECURITY_ATTRIBUTES));
            sa.lpSecurityDescriptor = sdPin.AddrOfPinnedObject();
            sa.bInheritHandle = false;

            uint openMode = AgyAcpNativeV1.PIPE_ACCESS_DUPLEX | AgyAcpNativeV1.FILE_FLAG_OVERLAPPED;
            if (firstInstance) {
                openMode |= AgyAcpNativeV1.FILE_FLAG_FIRST_PIPE_INSTANCE;
            }
            uint pipeMode = AgyAcpNativeV1.PIPE_TYPE_BYTE
                | AgyAcpNativeV1.PIPE_READMODE_BYTE
                | AgyAcpNativeV1.PIPE_WAIT
                | AgyAcpNativeV1.PIPE_REJECT_REMOTE_CLIENTS;

            string fullPipePath = _pipeName.StartsWith(@"\\.\pipe\", StringComparison.OrdinalIgnoreCase)
                ? _pipeName
                : @"\\.\pipe\" + _pipeName;

            rawHandle = AgyAcpNativeV1.CreateNamedPipeW(
                fullPipePath,
                openMode,
                pipeMode,
                AgyAcpNativeV1.PIPE_UNLIMITED_INSTANCES,
                65536,
                65536,
                0,
                ref sa
            );
            if (rawHandle == IntPtr.Zero || rawHandle == AgyAcpNativeV1.INVALID_HANDLE_VALUE) {
                win32Err = Marshal.GetLastWin32Error();
                return null;
            }
        } finally {
            if (sdPin.IsAllocated) {
                sdPin.Free();
            }
        }

        SafePipeHandle safeHandle = new SafePipeHandle(rawHandle, true);
        try {
            return new NamedPipeServerStream(PipeDirection.InOut, true, false, safeHandle);
        } catch {
            safeHandle.Dispose();
            throw;
        }
    }

    private void AcceptLoop() {
        try {
            while (Volatile.Read(ref _disposed) == 0) {
                NamedPipeServerStream currentPipe;
                lock (_listenLock) {
                    currentPipe = _listenPipe;
                    if (currentPipe == null && Volatile.Read(ref _disposed) == 0) {
                        currentPipe = CreateListeningPipe(false);
                        _listenPipe = currentPipe;
                    }
                }
                if (currentPipe == null) break;

                IAsyncResult ar = null;
                try {
                    ar = currentPipe.BeginWaitForConnection(null, null);
                } catch (Exception ex) {
                    if (Volatile.Read(ref _disposed) != 0) break;
                    SetError("BeginWaitForConnection failed: " + ex.Message);
                    SafeDisposePipe(currentPipe);
                    lock (_listenLock) {
                        if (object.ReferenceEquals(_listenPipe, currentPipe)) _listenPipe = null;
                    }
                    Thread.Sleep(200);
                    continue;
                }

                WaitHandle[] handles = new WaitHandle[] { ar.AsyncWaitHandle, _stopEvent };
                int idx = WaitHandle.WaitAny(handles);
                if (idx == 1 || Volatile.Read(ref _disposed) != 0) {
                    SafeDisposePipe(currentPipe);
                    break;
                }

                try {
                    currentPipe.EndWaitForConnection(ar);
                } catch (Exception ex) {
                    if (Volatile.Read(ref _disposed) != 0) break;
                    SetError("EndWaitForConnection failed: " + ex.Message);
                    SafeDisposePipe(currentPipe);
                    lock (_listenLock) {
                        if (object.ReferenceEquals(_listenPipe, currentPipe)) _listenPipe = null;
                    }
                    continue;
                }

                // 다음 클라이언트를 바로 받을 수 있게 새 리스닝 파이프를 즉시 교체한다.
                NamedPipeServerStream nextPipe = null;
                if (Volatile.Read(ref _disposed) == 0) {
                    try { nextPipe = CreateListeningPipe(false); } catch (Exception ex) {
                        SetError("CreateListeningPipe failed: " + ex.Message);
                    }
                }
                lock (_listenLock) {
                    if (object.ReferenceEquals(_listenPipe, currentPipe)) {
                        _listenPipe = nextPipe;
                    } else if (nextPipe != null) {
                        SafeDisposePipe(nextPipe);
                    }
                }

                int seq = Interlocked.Increment(ref _clientSeq);
                NamedPipeServerStream clientPipe = currentPipe;
                Thread t = new Thread(delegate() {
                    HandleClientConnection(clientPipe);
                });
                t.IsBackground = true;
                t.Name = "AgyAcpClient-" + seq;
                t.Start();
            }
        } catch (Exception ex) {
            if (Volatile.Read(ref _disposed) == 0) {
                SetError("AcceptLoop fatal error: " + ex.Message);
            }
        } finally {
            _isRunning = false;
        }
    }

    private void IdleLoop() {
        DateTime lastWallUtc = DateTime.UtcNow;
        try {
            while (Volatile.Read(ref _disposed) == 0) {
                if (_stopEvent.WaitOne(10000)) break;
                if (Volatile.Read(ref _disposed) != 0) break;

                DateTime nowUtc = DateTime.UtcNow;
                double wallDeltaSec = Math.Abs((nowUtc - lastWallUtc).TotalSeconds);
                lastWallUtc = nowUtc;

                ChildInstance toKill = null;
                string killReason = null;

                lock (_stateLock) {
                    bool hasActive = (_allActiveTurns.Count > 0 || _activeTurnsBySession.Count > 0);
                    if (_child != null && _child.IsAlive) {
                        if (wallDeltaSec > 60.0 && !hasActive) {
                            toKill = _child;
                            _child = null;
                            killReason = string.Format(CultureInfo.InvariantCulture, "clock jump ({0:F1}s); stopping idle ACP process", wallDeltaSec);
                        } else if (_idleMinutes > 0) {
                            // 15분 미사용 세션 제거
                            List<string> stale = null;
                            foreach (KeyValuePair<string, DateTime> kv in _child.Sessions) {
                                if (!_activeTurnsBySession.ContainsKey(kv.Key) && (nowUtc - kv.Value).TotalMinutes >= _idleMinutes) {
                                    if (stale == null) stale = new List<string>();
                                    stale.Add(kv.Key);
                                }
                            }
                            if (stale != null) {
                                for (int i = 0; i < stale.Count; i++) {
                                    _child.Sessions.Remove(stale[i]);
                                    _lastUsageBySession.Remove(stale[i]);
                                }
                            }
                            // 진행 중 턴이 없고 15분 유휴면 프로세스 종료
                            if (!hasActive && (nowUtc - _lastActivityUtc).TotalMinutes >= _idleMinutes) {
                                toKill = _child;
                                _child = null;
                                killReason = string.Format(CultureInfo.InvariantCulture, "idle {0}m; stopping ACP process", _idleMinutes);
                            }
                        }
                    }
                }

                if (toKill != null) {
                    Log(killReason);
                    KillChild(toKill, killReason);
                }
            }
        } catch (Exception ex) {
            if (Volatile.Read(ref _disposed) == 0) {
                SetError("IdleLoop error: " + ex.Message);
            }
        }
    }

    public void Reset(string reason) {
        string msg = string.IsNullOrEmpty(reason) ? "reset" : reason;
        Log("Reset requested: " + msg);
        Interlocked.Increment(ref _resetEpoch);
        ChildInstance childToKill = null;
        List<ActiveTurn> turnsToAbort = null;
        lock (_stateLock) {
            childToKill = _child;
            _child = null;
            if (_allActiveTurns.Count > 0) {
                turnsToAbort = new List<ActiveTurn>(_allActiveTurns);
            }
        }
        if (turnsToAbort != null) {
            for (int i = 0; i < turnsToAbort.Count; i++) {
                turnsToAbort[i].Abort("ACP host reset: " + msg);
            }
        }
        if (childToKill != null) {
            KillChild(childToKill, "ACP host reset: " + msg);
        }
    }

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _isRunning = false;
        try { _stopEvent.Set(); } catch { }

        NamedPipeServerStream lp = null;
        lock (_listenLock) {
            lp = _listenPipe;
            _listenPipe = null;
        }
        SafeDisposePipe(lp);

        ChildInstance childToKill = null;
        List<ActiveTurn> turnsToAbort = null;
        lock (_stateLock) {
            childToKill = _child;
            _child = null;
            if (_allActiveTurns.Count > 0) {
                turnsToAbort = new List<ActiveTurn>(_allActiveTurns);
            }
        }
        if (turnsToAbort != null) {
            for (int i = 0; i < turnsToAbort.Count; i++) {
                turnsToAbort[i].Abort("ACP host disposed");
                SafeDisposePipe(turnsToAbort[i].Pipe);
            }
        }
        if (childToKill != null) {
            KillChild(childToKill, "ACP host disposed");
        }

        try { if (_acceptThread != null && _acceptThread.IsAlive) _acceptThread.Join(2000); } catch { }
        try { if (_idleThread != null && _idleThread.IsAlive) _idleThread.Join(2000); } catch { }
        try { _stopEvent.Close(); } catch { }
        Log("ACP host disposed");
    }

    private ChildInstance EnsureChildInitialized(out int errorCode, out string errorMessage) {
        errorCode = -32000;
        errorMessage = null;
        lock (_childStartLock) {
            ChildInstance existing = null;
            lock (_stateLock) {
                existing = _child;
            }
            if (existing != null && existing.IsAlive && existing.Initialized) {
                return existing;
            }
            if (existing != null) {
                lock (_stateLock) {
                    if (object.ReferenceEquals(_child, existing)) _child = null;
                }
                KillChild(existing, "replacing dead ACP child");
            }

            if (Volatile.Read(ref _disposed) != 0) {
                errorMessage = "ACP host is disposed";
                return null;
            }

            lock (_stateLock) {
                _lastChildStderrTail = "";
            }

            int startEpoch = Volatile.Read(ref _resetEpoch);
            ChildInstance created = null;
            try {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = _filePath;
                psi.Arguments = _arguments;
                psi.WorkingDirectory = string.IsNullOrEmpty(_workingDirectory) ? Environment.CurrentDirectory : _workingDirectory;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.RedirectStandardInput = true;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.StandardOutputEncoding = Utf8NoBom;
                psi.StandardErrorEncoding = Utf8NoBom;

                Process proc = new Process();
                proc.StartInfo = psi;
                if (!proc.Start()) {
                    errorMessage = "Failed to start ACP child process";
                    SetError(errorMessage);
                    return null;
                }

                IntPtr job = AgyAcpNativeV1.CreateJobObjectW(IntPtr.Zero, null);
                if (job != IntPtr.Zero) {
                    AgyAcpNativeV1.JOBOBJECT_EXTENDED_LIMIT_INFORMATION info = new AgyAcpNativeV1.JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
                    info.BasicLimitInformation.LimitFlags = AgyAcpNativeV1.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                    uint len = (uint)Marshal.SizeOf(typeof(AgyAcpNativeV1.JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
                    if (!AgyAcpNativeV1.SetInformationJobObject(job, AgyAcpNativeV1.JobObjectExtendedLimitInformation, ref info, len)) {
                        int err = Marshal.GetLastWin32Error();
                        Log("SetInformationJobObject failed: Win32=" + err);
                        AgyAcpNativeV1.CloseHandle(job);
                        job = IntPtr.Zero;
                    } else if (!AgyAcpNativeV1.AssignProcessToJobObject(job, proc.Handle)) {
                        int err = Marshal.GetLastWin32Error();
                        Log("AssignProcessToJobObject failed: Win32=" + err);
                        AgyAcpNativeV1.CloseHandle(job);
                        job = IntPtr.Zero;
                    }
                }

                created = new ChildInstance();
                created.Process = proc;
                created.Pid = proc.Id;
                created.JobHandle = job;

                created.StdoutThread = new Thread(delegate() {
                    ChildStdoutLoop(created);
                });
                created.StdoutThread.IsBackground = true;
                created.StdoutThread.Name = "AgyAcpStdout-" + created.Pid;
                created.StdoutThread.Start();

                created.StderrThread = new Thread(delegate() {
                    ChildStderrLoop(created);
                });
                created.StderrThread.IsBackground = true;
                created.StderrThread.Name = "AgyAcpStderr-" + created.Pid;
                created.StderrThread.Start();

                Log("ACP child started: PID=" + created.Pid);

                // initialize RPC
                Dictionary<string, object> fsCap = new Dictionary<string, object>();
                fsCap["readTextFile"] = false;
                fsCap["writeTextFile"] = false;

                Dictionary<string, object> clientCaps = new Dictionary<string, object>();
                clientCaps["fs"] = fsCap;
                clientCaps["terminal"] = false;

                Dictionary<string, object> initParams = new Dictionary<string, object>();
                initParams["protocolVersion"] = 1;
                initParams["clientCapabilities"] = clientCaps;

                PendingRpc initRpc = SendRpcRequest(created, "initialize", initParams);
                if (!initRpc.Done.Wait(30000)) {
                    RemovePendingRpc(created, initRpc);
                    errorMessage = "ACP initialize timed out";
                    SetError(errorMessage);
                    KillChild(created, errorMessage);
                    return null;
                }
                if (initRpc.HasError) {
                    errorCode = initRpc.ErrorCode;
                    errorMessage = "ACP initialize failed: " + (initRpc.ErrorMessage ?? "unknown error");
                    SetError(errorMessage);
                    KillChild(created, errorMessage);
                    return null;
                }

                bool abortedDuringInit = false;
                lock (_stateLock) {
                    if (Volatile.Read(ref _disposed) != 0 || Volatile.Read(ref _resetEpoch) != startEpoch) {
                        abortedDuringInit = true;
                    } else {
                        created.Initialized = true;
                        _child = created;
                        _lastActivityUtc = DateTime.UtcNow;
                    }
                }
                if (abortedDuringInit) {
                    errorMessage = Volatile.Read(ref _disposed) != 0 ? "ACP host disposed during initialize" : "ACP host reset during initialize";
                    KillChild(created, errorMessage);
                    return null;
                }
                Log("ACP child initialized: PID=" + created.Pid);
                return created;
            } catch (Exception ex) {
                errorMessage = "ACP child startup error: " + ex.Message;
                SetError(errorMessage);
                if (created != null) {
                    KillChild(created, errorMessage);
                }
                return null;
            }
        }
    }

    private void KillChild(ChildInstance child, string reason) {
        if (child == null) return;
        if (Interlocked.Exchange(ref child.Killed, 1) != 0) return;

        string tail = child.GetStderrTail();
        if (!string.IsNullOrEmpty(tail)) {
            lock (_stateLock) {
                _lastChildStderrTail = tail;
            }
        }

        FailAllPendingRpcs(child, reason ?? "ACP child terminated");

        try {
            if (child.Process != null) {
                try { child.Process.StandardInput.BaseStream.Close(); } catch { }
            }
        } catch { }

        IntPtr job = child.JobHandle;
        child.JobHandle = IntPtr.Zero;
        if (job != IntPtr.Zero) {
            try { AgyAcpNativeV1.TerminateJobObject(job, 1); } catch { }
            try { AgyAcpNativeV1.CloseHandle(job); } catch { }
        }

        if (child.Process != null) {
            try {
                if (!child.Process.HasExited) {
                    child.Process.Kill();
                }
            } catch { }
            try { child.Process.WaitForExit(3000); } catch { }
            try { child.Process.Dispose(); } catch { }
        }

        lock (_stateLock) {
            if (object.ReferenceEquals(_child, child)) {
                _child = null;
            }
            child.Sessions.Clear();
        }
    }

    private void FailAllPendingRpcs(ChildInstance child, string reason) {
        List<PendingRpc> toFail;
        lock (child.RpcLock) {
            toFail = new List<PendingRpc>(child.PendingRpcs.Values);
            child.PendingRpcs.Clear();
        }
        for (int i = 0; i < toFail.Count; i++) {
            PendingRpc r = toFail[i];
            r.HasError = true;
            r.IsRpcError = false;
            r.ErrorCode = -32000;
            r.ErrorMessage = reason ?? "ACP child exited";
            try { r.Done.Set(); } catch { }
        }
    }

    private void RemovePendingRpc(ChildInstance child, PendingRpc target) {
        lock (child.RpcLock) {
            string foundKey = null;
            foreach (KeyValuePair<string, PendingRpc> kv in child.PendingRpcs) {
                if (object.ReferenceEquals(kv.Value, target)) {
                    foundKey = kv.Key;
                    break;
                }
            }
            if (foundKey != null) {
                child.PendingRpcs.Remove(foundKey);
            }
        }
    }

    private PendingRpc SendRpcRequest(ChildInstance child, string method, Dictionary<string, object> prms) {
        int id = Interlocked.Increment(ref child.NextRpcId);
        string idKey = id.ToString(CultureInfo.InvariantCulture);
        PendingRpc pending = new PendingRpc();

        lock (child.RpcLock) {
            if (Volatile.Read(ref child.Killed) != 0) {
                pending.HasError = true;
                pending.IsRpcError = false;
                pending.ErrorCode = -32000;
                pending.ErrorMessage = "ACP child is not running";
                try { pending.Done.Set(); } catch (ObjectDisposedException) { }
                return pending;
            }
            child.PendingRpcs[idKey] = pending;
        }

        Dictionary<string, object> msg = new Dictionary<string, object>();
        msg["jsonrpc"] = "2.0";
        msg["id"] = id;
        msg["method"] = method;
        if (prms != null) {
            msg["params"] = prms;
        }

        try {
            WriteChildStdinLine(child, AgyAcpJsonV1.Serialize(msg));
        } catch (Exception ex) {
            lock (child.RpcLock) {
                child.PendingRpcs.Remove(idKey);
            }
            pending.HasError = true;
            pending.IsRpcError = false;
            pending.ErrorCode = -32000;
            pending.ErrorMessage = "Failed to write ACP stdin: " + ex.Message;
            try { pending.Done.Set(); } catch (ObjectDisposedException) { }
        }
        return pending;
    }

    private void SendRpcNotification(ChildInstance child, string method, Dictionary<string, object> prms) {
        Dictionary<string, object> msg = new Dictionary<string, object>();
        msg["jsonrpc"] = "2.0";
        msg["method"] = method;
        if (prms != null) {
            msg["params"] = prms;
        }
        WriteChildStdinLine(child, AgyAcpJsonV1.Serialize(msg));
    }

    private void WriteChildStdinLine(ChildInstance child, string jsonLine) {
        byte[] bytes = Utf8NoBom.GetBytes((jsonLine ?? "") + "\n");
        lock (child.StdinLock) {
            Stream baseStream = child.Process.StandardInput.BaseStream;
            baseStream.Write(bytes, 0, bytes.Length);
            baseStream.Flush();
        }
    }

    private void ChildStdoutLoop(ChildInstance child) {
        try {
            StreamReader reader = child.Process.StandardOutput;
            string line;
            while ((line = reader.ReadLine()) != null) {
                if (line.Length > 0 && line[0] == '\uFEFF') {
                    line = line.Substring(1);
                }
                if (string.IsNullOrWhiteSpace(line)) continue;
                try {
                    HandleChildMessage(child, line);
                } catch (Exception ex) {
                    Log("Error handling ACP stdout line: " + ex.Message);
                }
            }
        } catch (Exception ex) {
            if (Volatile.Read(ref child.Killed) == 0 && Volatile.Read(ref _disposed) == 0) {
                Log("ACP stdout reader error: " + ex.Message);
            }
        } finally {
            FailAllPendingRpcs(child, "ACP child stdout closed");
            lock (_stateLock) {
                if (object.ReferenceEquals(_child, child)) {
                    _child = null;
                }
                child.Sessions.Clear();
            }
        }
    }

    private void ChildStderrLoop(ChildInstance child) {
        try {
            StreamReader reader = child.Process.StandardError;
            string line;
            while ((line = reader.ReadLine()) != null) {
                if (string.IsNullOrWhiteSpace(line)) continue;
                string clipped = line.Length > 500 ? line.Substring(0, 500) : line;
                child.AppendStderrLine(clipped);
                Log("[child stderr] " + clipped);
            }
        } catch {
            // stderr 종료 시 무시
        } finally {
            string tail = child.GetStderrTail();
            if (!string.IsNullOrEmpty(tail)) {
                lock (_stateLock) {
                    _lastChildStderrTail = tail;
                }
            }
        }
    }

    private string GetStderrTail(ChildInstance preferredChild) {
        if (preferredChild != null) {
            string t = preferredChild.GetStderrTail();
            if (!string.IsNullOrEmpty(t)) return t;
        }
        lock (_stateLock) {
            if (_child != null) {
                string t = _child.GetStderrTail();
                if (!string.IsNullOrEmpty(t)) return t;
            }
            return _lastChildStderrTail ?? "";
        }
    }

    private void HandleChildMessage(ChildInstance child, string line) {
        object parsed = AgyAcpJsonV1.Deserialize(line);
        IDictionary<string, object> dict = parsed as IDictionary<string, object>;
        if (dict == null) return;

        lock (_stateLock) {
            _lastActivityUtc = DateTime.UtcNow;
        }

        object idObj;
        bool hasId = dict.TryGetValue("id", out idObj) && idObj != null;
        string method = GetString(dict, "method", null);

        // 1. Response (has id, no method)
        if (hasId && string.IsNullOrEmpty(method)) {
            string idKey = Convert.ToString(idObj, CultureInfo.InvariantCulture);
            PendingRpc pending = null;
            lock (child.RpcLock) {
                if (child.PendingRpcs.TryGetValue(idKey, out pending)) {
                    child.PendingRpcs.Remove(idKey);
                }
            }
            if (pending != null) {
                object errObj;
                if (dict.TryGetValue("error", out errObj) && errObj != null) {
                    pending.HasError = true;
                    pending.IsRpcError = true;
                    IDictionary<string, object> errDict = errObj as IDictionary<string, object>;
                    if (errDict != null) {
                        pending.ErrorCode = GetInt(errDict, "code", -32000);
                        pending.ErrorMessage = GetString(errDict, "message", "ACP RPC error");
                    } else {
                        pending.ErrorCode = -32000;
                        pending.ErrorMessage = Convert.ToString(errObj, CultureInfo.InvariantCulture);
                    }
                } else {
                    object resObj;
                    dict.TryGetValue("result", out resObj);
                    pending.Result = resObj;
                }
                try { pending.Done.Set(); } catch (ObjectDisposedException) { }
            }
            return;
        }

        // 2. Agent-initiated request (has id AND method)
        if (hasId && !string.IsNullOrEmpty(method)) {
            IDictionary<string, object> reqParams = GetDict(dict, "params");
            if (string.Equals(method, "session/request_permission", StringComparison.Ordinal)) {
                HandlePermissionRequest(child, idObj, reqParams);
            } else {
                Log("Unhandled ACP agent request: method=" + method + " id=" + Convert.ToString(idObj, CultureInfo.InvariantCulture));
                Dictionary<string, object> errBody = new Dictionary<string, object>();
                errBody["code"] = -32601;
                errBody["message"] = "Method not found: " + method;
                Dictionary<string, object> reply = new Dictionary<string, object>();
                reply["jsonrpc"] = "2.0";
                reply["id"] = idObj;
                reply["error"] = errBody;
                try { WriteChildStdinLine(child, AgyAcpJsonV1.Serialize(reply)); } catch { }
            }
            return;
        }

        // 3. Notification (method without id)
        if (!string.IsNullOrEmpty(method)) {
            if (string.Equals(method, "session/update", StringComparison.Ordinal)) {
                IDictionary<string, object> prms = GetDict(dict, "params");
                if (prms == null) return;
                string sid = GetString(prms, "sessionId", "");
                IDictionary<string, object> upd = GetDict(prms, "update");
                if (upd == null) return;

                string kind = GetString(upd, "sessionUpdate", "");
                if (string.Equals(kind, "available_commands_update", StringComparison.Ordinal)) {
                    TryPersistAvailableCommands(upd);
                }
                if (string.IsNullOrEmpty(sid)) return;

                bool isUsageUpdate = string.Equals(kind, "usage_update", StringComparison.Ordinal);
                bool hasUsed = false;
                long usedVal = 0;
                bool hasSize = false;
                long sizeVal = 0;
                if (isUsageUpdate) {
                    ExtractUsageUpdate(upd, out hasUsed, out usedVal, out hasSize, out sizeVal);
                    if (hasUsed || hasSize) {
                        lock (_stateLock) {
                            SessionUsage su;
                            if (!_lastUsageBySession.TryGetValue(sid, out su) || su == null) {
                                su = new SessionUsage();
                                _lastUsageBySession[sid] = su;
                            }
                            if (hasUsed) {
                                su.HasUsed = true;
                                su.Used = usedVal;
                            }
                            if (hasSize) {
                                su.HasSize = true;
                                su.Size = sizeVal;
                            }
                        }
                    }
                }

                ActiveTurn turn = null;
                lock (_stateLock) {
                    _activeTurnsBySession.TryGetValue(sid, out turn);
                }
                if (turn != null) {
                    bool accepting;
                    lock (turn.Lock) {
                        accepting = turn.AcceptingPromptOutput;
                    }
                    if (accepting) {
                        if (!string.IsNullOrEmpty(kind)) {
                            turn.RecordUpdateKind(kind);
                        }
                        if (string.Equals(kind, "agent_message_chunk", StringComparison.Ordinal)) {
                            IDictionary<string, object> content = GetDict(upd, "content");
                            if (content != null) {
                                string cType = GetString(content, "type", "text");
                                if (string.Equals(cType, "text", StringComparison.OrdinalIgnoreCase)) {
                                    string chunkText = GetString(content, "text", null);
                                    if (!string.IsNullOrEmpty(chunkText)) {
                                        turn.AppendText(chunkText);
                                    }
                                }
                            }
                        }
                        if (isUsageUpdate && (hasUsed || hasSize)) {
                            Dictionary<string, object> uEv = new Dictionary<string, object>();
                            uEv["ev"] = "usage";
                            if (hasUsed) uEv["used"] = usedVal;
                            if (hasSize) uEv["size"] = sizeVal;
                            uEv["phase"] = "turn";
                            turn.EnqueueOutbound(AgyAcpJsonV1.Serialize(uEv));
                        }
                        if (!string.IsNullOrEmpty(kind)) {
                            Dictionary<string, object> ev = new Dictionary<string, object>();
                            ev["ev"] = "activity";
                            ev["kind"] = kind;
                            if (string.Equals(kind, "agent_thought_chunk", StringComparison.Ordinal)) {
                                IDictionary<string, object> content = GetDict(upd, "content");
                                if (content != null) {
                                    string cType = GetString(content, "type", "text");
                                    if (string.Equals(cType, "text", StringComparison.OrdinalIgnoreCase)) {
                                        string thoughtText = GetString(content, "text", null);
                                        if (!string.IsNullOrEmpty(thoughtText)) {
                                            ev["text"] = thoughtText.Length > 2000 ? thoughtText.Substring(0, 2000) : thoughtText;
                                        }
                                    }
                                }
                            } else if (string.Equals(kind, "tool_call", StringComparison.Ordinal) ||
                                       string.Equals(kind, "tool_call_update", StringComparison.Ordinal)) {
                                string tcId = GetString(upd, "toolCallId", null);
                                string tcTitle = GetString(upd, "title", null);
                                string tcKind = GetString(upd, "kind", null);
                                string tcStatus = GetString(upd, "status", null);
                                if (!string.IsNullOrEmpty(tcId)) ev["toolCallId"] = tcId;
                                if (!string.IsNullOrEmpty(tcTitle)) {
                                    ev["title"] = tcTitle.Length > 200 ? tcTitle.Substring(0, 200) : tcTitle;
                                }
                                if (!string.IsNullOrEmpty(tcKind)) ev["toolKind"] = tcKind;
                                if (!string.IsNullOrEmpty(tcStatus)) ev["status"] = tcStatus;
                            } else if (isUsageUpdate) {
                                if (hasUsed) ev["used"] = usedVal;
                                if (hasSize) ev["size"] = sizeVal;
                            }
                            turn.EnqueueOutbound(AgyAcpJsonV1.Serialize(ev));
                        }
                    }
                }
            }
        }
    }

    private void TryPersistAvailableCommands(IDictionary<string, object> upd) {
        string targetPath = _commandsFilePath;
        if (string.IsNullOrEmpty(targetPath) || string.IsNullOrWhiteSpace(targetPath)) return;

        try {
            List<Dictionary<string, object>> cmds = new List<Dictionary<string, object>>();
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            object rawArr;
            if (upd != null && upd.TryGetValue("availableCommands", out rawArr) && rawArr != null) {
                IEnumerable en = rawArr as IEnumerable;
                if (en != null && !(rawArr is string)) {
                    foreach (object item in en) {
                        IDictionary<string, object> itemDict = item as IDictionary<string, object>;
                        if (itemDict == null) continue;
                        string rawName = GetString(itemDict, "name", "").Trim().TrimStart('/');
                        if (string.IsNullOrEmpty(rawName)) continue;
                        if (!seen.Add(rawName)) continue;
                        string desc = GetString(itemDict, "description", "").Trim();
                        Dictionary<string, object> entry = new Dictionary<string, object>();
                        entry["name"] = rawName;
                        entry["description"] = desc;
                        cmds.Add(entry);
                    }
                }
            }

            cmds.Sort(delegate(Dictionary<string, object> a, Dictionary<string, object> b) {
                string na = GetString(a, "name", "");
                string nb = GetString(b, "name", "");
                int c = StringComparer.OrdinalIgnoreCase.Compare(na, nb);
                if (c != 0) return c;
                return StringComparer.Ordinal.Compare(na, nb);
            });

            string cmdsJson = AgyAcpJsonV1.Serialize(cmds.ToArray());

            lock (_commandsWriteLock) {
                if (_lastCommandsJson != null && string.Equals(_lastCommandsJson, cmdsJson, StringComparison.Ordinal)) {
                    return;
                }

                Dictionary<string, object> payload = new Dictionary<string, object>();
                payload["slot_id"] = _slotId ?? "";
                payload["updated_at"] = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", CultureInfo.InvariantCulture);
                payload["agy_version"] = _agyVersion ?? "";
                payload["commands"] = cmds.ToArray();

                string fullJson = AgyAcpJsonV1.Serialize(payload);
                string dir = Path.GetDirectoryName(targetPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) {
                    Directory.CreateDirectory(dir);
                }

                string tmpPath = targetPath + "." + Process.GetCurrentProcess().Id.ToString(CultureInfo.InvariantCulture) + "." + Guid.NewGuid().ToString("N") + ".tmp";
                try {
                    File.WriteAllText(tmpPath, fullJson, Utf8NoBom);
                    for (int attempt = 0; attempt < 4; attempt++) {
                        try {
                            if (File.Exists(targetPath)) {
                                File.Replace(tmpPath, targetPath, null, true);
                            } else {
                                File.Move(tmpPath, targetPath);
                            }
                            break;
                        } catch (IOException) {
                            if (attempt >= 3) throw;
                            Thread.Sleep(30);
                        }
                    }
                    _lastCommandsJson = cmdsJson;
                } finally {
                    try {
                        if (File.Exists(tmpPath)) File.Delete(tmpPath);
                    } catch { }
                }
            }
        } catch (Exception ex) {
            Log("Failed to write ACP commands file (" + targetPath + "): " + ex.Message);
        }
    }

    private void HandlePermissionRequest(ChildInstance child, object idObj, IDictionary<string, object> prms) {
        string sid = prms != null ? GetString(prms, "sessionId", "") : "";
        string rejectOnceOptionId = null;
        string firstRejectOptionId = null;

        if (prms != null) {
            object optsObj;
            if (prms.TryGetValue("options", out optsObj) && optsObj != null) {
                IEnumerable opts = optsObj as IEnumerable;
                if (opts != null && !(optsObj is string)) {
                    foreach (object item in opts) {
                        IDictionary<string, object> optDict = item as IDictionary<string, object>;
                        if (optDict == null) continue;
                        string optKind = GetString(optDict, "kind", "");
                        string optId = GetString(optDict, "optionId", "");
                        if (string.IsNullOrEmpty(optKind) || string.IsNullOrEmpty(optId)) continue;
                        if (string.Equals(optKind, "reject_once", StringComparison.OrdinalIgnoreCase)) {
                            if (rejectOnceOptionId == null) {
                                rejectOnceOptionId = optId;
                            }
                        } else if (optKind.StartsWith("reject", StringComparison.OrdinalIgnoreCase)) {
                            if (firstRejectOptionId == null) {
                                firstRejectOptionId = optId;
                            }
                        }
                    }
                }
            }
        }

        string chosenOptionId = rejectOnceOptionId ?? firstRejectOptionId;
        bool isSelected = !string.IsNullOrEmpty(chosenOptionId);
        string outcomeKind = isSelected ? "selected" : "cancelled";

        IDictionary<string, object> toolCall = prms != null ? GetDict(prms, "toolCall") : null;
        string toolKind = toolCall != null ? GetString(toolCall, "kind", "") : "";
        string rawTitle = toolCall != null ? GetString(toolCall, "title", "") : "";
        string logTitle = (rawTitle ?? "").Replace("\r\n", " ").Replace("\r", " ").Replace("\n", " ");
        if (logTitle.Length > 80) logTitle = logTitle.Substring(0, 80);

        Dictionary<string, object> outcome = new Dictionary<string, object>();
        outcome["outcome"] = outcomeKind;
        if (isSelected) {
            outcome["optionId"] = chosenOptionId;
        }

        Dictionary<string, object> resultObj = new Dictionary<string, object>();
        resultObj["outcome"] = outcome;

        Dictionary<string, object> reply = new Dictionary<string, object>();
        reply["jsonrpc"] = "2.0";
        reply["id"] = idObj;
        reply["result"] = resultObj;

        Log(string.Format(
            CultureInfo.InvariantCulture,
            "ACP session/request_permission denied: id={0} session={1} outcome={2} optionId={3} toolKind={4} title={5} skipPermissions={6}",
            Convert.ToString(idObj, CultureInfo.InvariantCulture),
            sid,
            outcomeKind,
            isSelected ? chosenOptionId : "",
            toolKind,
            logTitle,
            _skipPermissions ? "true" : "false"
        ));

        if (!string.IsNullOrEmpty(sid)) {
            ActiveTurn turn = null;
            lock (_stateLock) {
                _activeTurnsBySession.TryGetValue(sid, out turn);
            }
            if (turn != null) {
                string evTitle = rawTitle ?? "";
                if (evTitle.Length > 200) evTitle = evTitle.Substring(0, 200);
                Dictionary<string, object> permEv = new Dictionary<string, object>();
                permEv["ev"] = "permission";
                permEv["toolKind"] = toolKind ?? "";
                permEv["title"] = evTitle;
                permEv["outcome"] = isSelected ? "rejected" : "cancelled";
                turn.EnqueueOutbound(AgyAcpJsonV1.Serialize(permEv));
            }
        }

        try {
            WriteChildStdinLine(child, AgyAcpJsonV1.Serialize(reply));
        } catch (Exception ex) {
            Log("Failed to send permission reply: " + ex.Message);
        }
    }

    private void HandleClientConnection(NamedPipeServerStream pipe) {
        ActiveTurn turn = new ActiveTurn();
        turn.Pipe = pipe;
        AsyncPipeLineReader pipeReader = new AsyncPipeLineReader(pipe);
        bool registeredInAll = false;
        bool gateAcquired = false;
        string acquiredOrigin = "chat";
        ChildInstance boundChild = null;
        bool promptSent = false;

        try {
            pipeReader.Start();
            string reqLine;
            if (!pipeReader.TryReadInitialLine(10000, out reqLine) || string.IsNullOrWhiteSpace(reqLine)) {
                return;
            }

            IDictionary<string, object> req = AgyAcpJsonV1.Deserialize(reqLine) as IDictionary<string, object>;
            if (req == null) {
                SendDoneEvent(pipe, turn, "error", "", null, -32700, "Invalid JSON request", true);
                return;
            }

            string op = GetString(req, "op", "");
            if (!string.Equals(op, "turn", StringComparison.OrdinalIgnoreCase)) {
                SendDoneEvent(pipe, turn, "error", "", null, -32601, "Unsupported op: " + op, true);
                return;
            }

            turn.TaskId = GetString(req, "task_id", "").Trim();
            string reqOrigin = GetString(req, "origin", "chat");
            string reqSessionId = GetString(req, "session_id", "").Trim();
            string reqCwd = GetString(req, "cwd", "").Trim();
            if (string.IsNullOrEmpty(reqCwd)) {
                reqCwd = string.IsNullOrEmpty(_workingDirectory) ? Environment.CurrentDirectory : _workingDirectory;
            }
            string reqPrompt = GetString(req, "prompt", "");
            string reqResumeContext = GetString(req, "resume_context", "");
            List<string> reqModels = GetStringList(req, "models");
            List<object> reqImages = GetObjectList(req, "images");

            string busyReason;
            if (!_concurrencyGate.TryAcquire(reqOrigin, out acquiredOrigin, out busyReason)) {
                Log(string.Format(
                    CultureInfo.InvariantCulture,
                    "ACP turn rejected (busy): task={0} origin={1} detail={2}",
                    string.IsNullOrEmpty(turn.TaskId) ? "-" : turn.TaskId,
                    acquiredOrigin,
                    busyReason ?? "acp host busy"
                ));
                SendDoneEvent(pipe, turn, "error", "", null, ErrorCodeHostBusy, busyReason ?? "acp host busy", false, null);
                return;
            }
            gateAcquired = true;

            lock (_stateLock) {
                _allActiveTurns.Add(turn);
                registeredInAll = true;
            }

            // 이후 들어오는 cancel 명령 또는 클라이언트 연결 끊김을 비동기로 감시한다.
            pipeReader.AttachCallbacks(
                delegate(string extraLine) {
                    if (string.IsNullOrWhiteSpace(extraLine)) return;
                    try {
                        IDictionary<string, object> cmd = AgyAcpJsonV1.Deserialize(extraLine) as IDictionary<string, object>;
                        if (cmd != null && string.Equals(GetString(cmd, "op", ""), "cancel", StringComparison.OrdinalIgnoreCase)) {
                            turn.RequestCancel("client_cancel");
                        }
                    } catch { }
                },
                delegate() {
                    turn.PipeBroken = true;
                    turn.RequestCancel("client_disconnect");
                }
            );

            // 1. 자식 프로세스 시작 및 initialize
            int initErrCode;
            string initErr;
            ChildInstance child = EnsureChildInitialized(out initErrCode, out initErr);
            if (child == null) {
                SendDoneEvent(pipe, turn, "error", "", null, initErrCode, initErr ?? "ACP host unavailable", true, null);
                return;
            }
            boundChild = child;

            // 2. 세션 확보 (재사용 -> session/load -> session/new)
            string sessionId = null;
            bool sessionLoaded = false;
            bool sessionRenewed = false;
            string currentModelFromNew = null;

            if (!string.IsNullOrEmpty(reqSessionId)) {
                bool alreadyInTable = false;
                lock (_stateLock) {
                    if (_activeTurnsBySession.ContainsKey(reqSessionId)) {
                        SendDoneEvent(pipe, turn, "error", "", null, -32001, "same session busy", false);
                        return;
                    }
                    _activeTurnsBySession[reqSessionId] = turn;
                    turn.BoundSessionId = reqSessionId;
                    alreadyInTable = child.Sessions.ContainsKey(reqSessionId);
                }

                if (alreadyInTable) {
                    sessionId = reqSessionId;
                    sessionLoaded = false;
                    sessionRenewed = false;
                } else {
                    Dictionary<string, object> loadParams = new Dictionary<string, object>();
                    loadParams["sessionId"] = reqSessionId;
                    loadParams["cwd"] = reqCwd;
                    loadParams["mcpServers"] = new object[0];

                    PendingRpc loadRpc = SendRpcRequest(child, "session/load", loadParams);
                    if (!loadRpc.Done.Wait(30000)) {
                        RemovePendingRpc(child, loadRpc);
                        SendDoneEvent(pipe, turn, "error", "", null, -32000, "session/load timed out", true);
                        return;
                    }
                    if (!loadRpc.HasError) {
                        sessionId = reqSessionId;
                        sessionLoaded = true;
                        sessionRenewed = false;
                        lock (_stateLock) {
                            child.Sessions[sessionId] = DateTime.UtcNow;
                        }
                    } else if (loadRpc.IsRpcError) {
                        // 없는 세션 등은 session/new 로 대체 (renewed = true)
                        string newSid;
                        string newModel;
                        int newErrCode;
                        string newErr;
                        if (!CreateNewSession(child, reqCwd, out newSid, out newModel, out newErrCode, out newErr)) {
                            SendDoneEvent(pipe, turn, "error", "", null, newErrCode, newErr ?? "session/new failed", true, boundChild);
                            return;
                        }
                        sessionId = newSid;
                        currentModelFromNew = newModel;
                        sessionLoaded = false;
                        sessionRenewed = true;
                        lock (_stateLock) {
                            if (turn.BoundSessionId != null && _activeTurnsBySession.ContainsKey(turn.BoundSessionId) && object.ReferenceEquals(_activeTurnsBySession[turn.BoundSessionId], turn)) {
                                _activeTurnsBySession.Remove(turn.BoundSessionId);
                            }
                            _activeTurnsBySession[sessionId] = turn;
                            turn.BoundSessionId = sessionId;
                            child.Sessions[sessionId] = DateTime.UtcNow;
                        }
                    } else {
                        SendDoneEvent(pipe, turn, "error", "", null, loadRpc.ErrorCode, loadRpc.ErrorMessage ?? "session/load transport error", true);
                        return;
                    }
                }
            } else {
                string newSid;
                string newModel;
                int newErrCode;
                string newErr;
                if (!CreateNewSession(child, reqCwd, out newSid, out newModel, out newErrCode, out newErr)) {
                    SendDoneEvent(pipe, turn, "error", "", null, newErrCode, newErr ?? "session/new failed", true, boundChild);
                    return;
                }
                sessionId = newSid;
                currentModelFromNew = newModel;
                sessionLoaded = false;
                sessionRenewed = false;
                lock (_stateLock) {
                    _activeTurnsBySession[sessionId] = turn;
                    turn.BoundSessionId = sessionId;
                    child.Sessions[sessionId] = DateTime.UtcNow;
                }
            }

            Dictionary<string, object> sessEv = new Dictionary<string, object>();
            sessEv["ev"] = "session";
            sessEv["session_id"] = sessionId;
            sessEv["loaded"] = sessionLoaded;
            sessEv["renewed"] = sessionRenewed;
            if (!WritePipeJson(pipe, sessEv)) {
                turn.PipeBroken = true;
                return;
            }

            if (IsTurnAbortedOrCancelled(turn)) {
                SendCancelledOrAbortedDone(pipe, turn, true);
                return;
            }

            // 3. 모델 설정 (models 순서대로 session/set_model)
            if (reqModels.Count > 0) {
                string chosenModel = null;
                int lastErrCode = -32602;
                string lastErrMsg = "All models failed session/set_model";

                for (int i = 0; i < reqModels.Count; i++) {
                    string candidate = reqModels[i];
                    Dictionary<string, object> smParams = new Dictionary<string, object>();
                    smParams["sessionId"] = sessionId;
                    smParams["modelId"] = candidate;

                    PendingRpc smRpc = SendRpcRequest(child, "session/set_model", smParams);
                    if (!smRpc.Done.Wait(30000)) {
                        RemovePendingRpc(child, smRpc);
                        lastErrCode = -32000;
                        lastErrMsg = "session/set_model timed out: " + candidate;
                        EmitModelEvent(pipe, candidate, false, lastErrMsg);
                        break;
                    }
                    if (!smRpc.HasError) {
                        chosenModel = candidate;
                        EmitModelEvent(pipe, candidate, true, null);
                        break;
                    }
                    lastErrCode = smRpc.ErrorCode;
                    lastErrMsg = smRpc.ErrorMessage ?? ("set_model failed: " + candidate);
                    EmitModelEvent(pipe, candidate, false, lastErrMsg);
                    if (!smRpc.IsRpcError) {
                        break;
                    }
                }

                if (string.IsNullOrEmpty(chosenModel)) {
                    SendDoneEvent(pipe, turn, "error", "", null, lastErrCode, lastErrMsg, true);
                    return;
                }
            } else if (!string.IsNullOrEmpty(currentModelFromNew)) {
                EmitModelEvent(pipe, currentModelFromNew, true, null);
            }

            if (IsTurnAbortedOrCancelled(turn)) {
                SendCancelledOrAbortedDone(pipe, turn, true);
                return;
            }

            // 4. prompt 직전 started 전송 및 출력 수신 활성화
            Dictionary<string, object> startedEv = new Dictionary<string, object>();
            startedEv["ev"] = "started";
            if (!WritePipeJson(pipe, startedEv)) {
                turn.PipeBroken = true;
                return;
            }

            lock (turn.Lock) {
                turn.AcceptingPromptOutput = true;
            }
            promptSent = true;

            bool hasBeforeUsed = false;
            long beforeUsed = 0;
            bool hasBeforeSize = false;
            long beforeSize = 0;
            lock (_stateLock) {
                SessionUsage prevUsage;
                if (_lastUsageBySession.TryGetValue(sessionId, out prevUsage) && prevUsage != null) {
                    hasBeforeUsed = prevUsage.HasUsed;
                    beforeUsed = prevUsage.Used;
                    hasBeforeSize = prevUsage.HasSize;
                    beforeSize = prevUsage.Size;
                }
            }
            if (hasBeforeUsed || hasBeforeSize) {
                Dictionary<string, object> beforeUsageEv = new Dictionary<string, object>();
                beforeUsageEv["ev"] = "usage";
                if (hasBeforeUsed) beforeUsageEv["used"] = beforeUsed;
                if (hasBeforeSize) beforeUsageEv["size"] = beforeSize;
                beforeUsageEv["phase"] = "before";
                turn.EnqueueOutbound(AgyAcpJsonV1.Serialize(beforeUsageEv));
            }

            List<object> promptBlocks = new List<object>();
            Dictionary<string, object> textBlk = new Dictionary<string, object>();
            textBlk["type"] = "text";
            textBlk["text"] = AgyAcpJsonV1.ComposePromptText(reqPrompt, reqResumeContext, sessionRenewed);
            promptBlocks.Add(textBlk);
            for (int i = 0; i < reqImages.Count; i++) {
                if (reqImages[i] != null) {
                    promptBlocks.Add(reqImages[i]);
                }
            }

            Dictionary<string, object> promptParams = new Dictionary<string, object>();
            promptParams["sessionId"] = sessionId;
            promptParams["prompt"] = promptBlocks.ToArray();

            PendingRpc promptRpc = SendRpcRequest(child, "session/prompt", promptParams);

            // 5. 이벤트 펌프 + 취소/연결끊김/유예 타이머 루프
            WaitHandle[] waitHandles = new WaitHandle[] { promptRpc.Done.WaitHandle, turn.WakeEvent };
            while (!promptRpc.Done.IsSet) {
                DrainTurnOutbound(pipe, turn);

                bool aborted;
                string abortMsg;
                bool cancelReq;
                bool cancelSent;
                string cancelReason;
                DateTime cancelDeadline;
                lock (turn.Lock) {
                    aborted = turn.Aborted;
                    abortMsg = turn.AbortMessage;
                    cancelReq = turn.CancelRequested;
                    cancelSent = turn.CancelSent;
                    cancelReason = turn.CancelReason;
                    cancelDeadline = turn.CancelDeadlineUtc;
                }

                if (aborted) {
                    break;
                }

                if (cancelReq && !cancelSent) {
                    DateTime deadline = DateTime.UtcNow.AddSeconds(_cancelGraceSec);
                    lock (turn.Lock) {
                        turn.CancelSent = true;
                        turn.CancelDeadlineUtc = deadline;
                    }
                    Log(string.Format(
                        CultureInfo.InvariantCulture,
                        "Sending session/cancel: session={0} reason={1} grace={2}s",
                        sessionId,
                        cancelReason ?? "cancel",
                        _cancelGraceSec
                    ));
                    try {
                        Dictionary<string, object> cancelParams = new Dictionary<string, object>();
                        cancelParams["sessionId"] = sessionId;
                        SendRpcNotification(child, "session/cancel", cancelParams);
                    } catch (Exception ex) {
                        Log("Failed to send session/cancel: " + ex.Message);
                    }
                } else if (cancelSent && DateTime.UtcNow >= cancelDeadline) {
                    string graceMsg = string.Format(
                        CultureInfo.InvariantCulture,
                        "session/cancel grace timeout ({0}s) exceeded; terminating ACP child PID={1}",
                        _cancelGraceSec,
                        child.Pid
                    );
                    Log(graceMsg);
                    KillChild(child, graceMsg);
                    break;
                }

                WaitHandle.WaitAny(waitHandles, 100);
            }

            // 6. 최종 이벤트 정리 및 done 전송
            lock (turn.Lock) {
                turn.AcceptingPromptOutput = false;
            }
            DrainTurnOutbound(pipe, turn);

            Log(string.Format(
                CultureInfo.InvariantCulture,
                "ACP turn update kinds: task={0} {1}",
                string.IsNullOrEmpty(turn.TaskId) ? "-" : turn.TaskId,
                turn.FormatUpdateKindSummary()
            ));

            bool wasAborted;
            string finalAbortMsg;
            bool wasCancelRequested;
            lock (turn.Lock) {
                wasAborted = turn.Aborted;
                finalAbortMsg = turn.AbortMessage;
                wasCancelRequested = turn.CancelRequested;
            }

            if (wasAborted) {
                SendDoneEvent(pipe, turn, "error", turn.GetText(), null, -32000, finalAbortMsg ?? "ACP host reset", false, boundChild);
            } else if (promptRpc.HasError) {
                string stopR = wasCancelRequested ? "cancelled" : "error";
                SendDoneEvent(pipe, turn, stopR, turn.GetText(), null, promptRpc.ErrorCode, promptRpc.ErrorMessage ?? "ACP prompt error", false, boundChild);
            } else {
                IDictionary<string, object> resDict = promptRpc.Result as IDictionary<string, object>;
                string stopReason = resDict != null ? GetString(resDict, "stopReason", "end_turn") : "end_turn";
                object usageObj = null;
                if (resDict != null) {
                    resDict.TryGetValue("usage", out usageObj);
                }
                SendDoneEvent(pipe, turn, stopReason, turn.GetText(), usageObj, 0, null, false, boundChild);
            }
            if (promptRpc.Done.IsSet) {
                try { promptRpc.Done.Dispose(); } catch { }
            }
        } catch (Exception ex) {
            SetError("Client handler error: " + ex.Message);
            SendDoneEvent(pipe, turn, "error", turn.GetText(), null, -32000, ex.Message, !promptSent, boundChild);
        } finally {
            pipeReader.Stop();
            lock (turn.Lock) {
                turn.AcceptingPromptOutput = false;
            }
            lock (_stateLock) {
                if (registeredInAll) {
                    _allActiveTurns.Remove(turn);
                }
                if (!string.IsNullOrEmpty(turn.BoundSessionId)) {
                    ActiveTurn cur;
                    if (_activeTurnsBySession.TryGetValue(turn.BoundSessionId, out cur) && object.ReferenceEquals(cur, turn)) {
                        _activeTurnsBySession.Remove(turn.BoundSessionId);
                    }
                    if (boundChild != null && boundChild.IsAlive && boundChild.Sessions.ContainsKey(turn.BoundSessionId)) {
                        boundChild.Sessions[turn.BoundSessionId] = DateTime.UtcNow;
                    }
                }
                _lastActivityUtc = DateTime.UtcNow;
            }
            if (gateAcquired) {
                _concurrencyGate.Release(acquiredOrigin);
            }
            SafeDisposePipe(pipe);
            pipeReader.Dispose();
            try { turn.WakeEvent.Close(); } catch { }
        }
    }

    private bool CreateNewSession(ChildInstance child, string cwd, out string sessionId, out string currentModel, out int errorCode, out string errorMessage) {
        sessionId = null;
        currentModel = null;
        errorCode = -32000;
        errorMessage = null;

        Dictionary<string, object> newParams = new Dictionary<string, object>();
        newParams["cwd"] = cwd;
        newParams["mcpServers"] = new object[0];

        PendingRpc newRpc = SendRpcRequest(child, "session/new", newParams);
        if (!newRpc.Done.Wait(30000)) {
            RemovePendingRpc(child, newRpc);
            errorMessage = "session/new timed out";
            return false;
        }
        if (newRpc.HasError) {
            errorCode = newRpc.ErrorCode;
            errorMessage = "session/new failed: " + (newRpc.ErrorMessage ?? "unknown error");
            return false;
        }

        IDictionary<string, object> resDict = newRpc.Result as IDictionary<string, object>;
        sessionId = resDict != null ? GetString(resDict, "sessionId", "") : "";
        if (string.IsNullOrEmpty(sessionId)) {
            errorMessage = "session/new returned empty sessionId";
            return false;
        }
        IDictionary<string, object> modelsDict = resDict != null ? GetDict(resDict, "models") : null;
        if (modelsDict != null) {
            currentModel = GetString(modelsDict, "currentModelId", null);
        }
        return true;
    }

    private bool IsTurnAbortedOrCancelled(ActiveTurn turn) {
        lock (turn.Lock) {
            return turn.Aborted || turn.CancelRequested;
        }
    }

    private void SendCancelledOrAbortedDone(NamedPipeServerStream pipe, ActiveTurn turn, bool hostUnavailableOnAbort) {
        bool aborted;
        string abortMsg;
        lock (turn.Lock) {
            aborted = turn.Aborted;
            abortMsg = turn.AbortMessage;
        }
        if (aborted) {
            SendDoneEvent(pipe, turn, "error", "", null, -32000, abortMsg ?? "ACP host reset", hostUnavailableOnAbort);
        } else {
            SendDoneEvent(pipe, turn, "cancelled", "", null, 0, null, false);
        }
    }

    private void EmitModelEvent(NamedPipeServerStream pipe, string model, bool ok, string errMsg) {
        Dictionary<string, object> ev = new Dictionary<string, object>();
        ev["ev"] = "model";
        ev["model"] = model;
        ev["ok"] = ok;
        if (!ok && !string.IsNullOrEmpty(errMsg)) {
            ev["error"] = errMsg;
        }
        WritePipeJson(pipe, ev);
    }

    private void DrainTurnOutbound(NamedPipeServerStream pipe, ActiveTurn turn) {
        string[] lines = turn.DrainOutbound();
        if (lines == null) return;
        for (int i = 0; i < lines.Length; i++) {
            if (!WritePipeRawLine(pipe, lines[i])) {
                turn.PipeBroken = true;
                turn.RequestCancel("client_disconnect");
                break;
            }
        }
    }

    private void SendDoneEvent(
        NamedPipeServerStream pipe,
        ActiveTurn turn,
        string stopReason,
        string text,
        object usage,
        int errCode,
        string errMessage,
        bool hostUnavailable
    ) {
        SendDoneEvent(pipe, turn, stopReason, text, usage, errCode, errMessage, hostUnavailable, null);
    }

    private void SendDoneEvent(
        NamedPipeServerStream pipe,
        ActiveTurn turn,
        string stopReason,
        string text,
        object usage,
        int errCode,
        string errMessage,
        bool hostUnavailable,
        ChildInstance childForStderr
    ) {
        if (turn != null && turn.PipeBroken) return;
        Dictionary<string, object> ev = new Dictionary<string, object>();
        ev["ev"] = "done";
        ev["stop_reason"] = stopReason ?? "";
        ev["text"] = text ?? "";
        ev["usage"] = usage;
        bool isError = !string.IsNullOrEmpty(errMessage) || string.Equals(stopReason, "error", StringComparison.OrdinalIgnoreCase);
        if (!string.IsNullOrEmpty(errMessage)) {
            Dictionary<string, object> errObj = new Dictionary<string, object>();
            errObj["code"] = errCode;
            errObj["message"] = errMessage;
            ev["error"] = errObj;
        } else {
            ev["error"] = null;
        }
        if (isError) {
            ev["stderr_tail"] = GetStderrTail(childForStderr);
        }
        ev["host_unavailable"] = hostUnavailable;
        if (errCode == ErrorCodeHostBusy) {
            ev["host_busy"] = true;
        }
        WritePipeJson(pipe, ev);
    }

    private bool WritePipeJson(NamedPipeServerStream pipe, Dictionary<string, object> obj) {
        return WritePipeRawLine(pipe, AgyAcpJsonV1.Serialize(obj));
    }

    private bool WritePipeRawLine(NamedPipeServerStream pipe, string jsonLine) {
        if (pipe == null) return false;
        try {
            if (!pipe.IsConnected) return false;
            byte[] bytes = Utf8NoBom.GetBytes((jsonLine ?? "") + "\n");
            pipe.Write(bytes, 0, bytes.Length);
            pipe.Flush();
            return true;
        } catch {
            return false;
        }
    }

    private static void SafeDisposePipe(NamedPipeServerStream pipe) {
        if (pipe == null) return;
        try { pipe.Dispose(); } catch { }
    }

    private void SetError(string msg) {
        _lastError = msg ?? "";
        Log("[ERROR] " + _lastError);
    }

    private void Log(string message) {
        if (string.IsNullOrEmpty(_logPath)) return;
        string line = string.Format(
            CultureInfo.InvariantCulture,
            "[{0}] [ACP] {1}{2}",
            DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture),
            message ?? "",
            Environment.NewLine
        );
        lock (_logLock) {
            try {
                string dir = Path.GetDirectoryName(_logPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) {
                    Directory.CreateDirectory(dir);
                }
                File.AppendAllText(_logPath, line, Utf8NoBom);
            } catch {
                // 로그 쓰기 실패는 무시
            }
        }
    }

    private static string GetString(IDictionary<string, object> dict, string key, string fallback) {
        if (dict == null) return fallback;
        object val;
        if (!dict.TryGetValue(key, out val) || val == null) return fallback;
        return Convert.ToString(val, CultureInfo.InvariantCulture);
    }

    private static int GetInt(IDictionary<string, object> dict, string key, int fallback) {
        if (dict == null) return fallback;
        object val;
        if (!dict.TryGetValue(key, out val) || val == null) return fallback;
        try { return Convert.ToInt32(val, CultureInfo.InvariantCulture); } catch { return fallback; }
    }

    private static bool TryGetLong(IDictionary<string, object> dict, string key, out long value) {
        value = 0;
        if (dict == null) return false;
        object val;
        if (!dict.TryGetValue(key, out val) || val == null) return false;
        if (val is bool) return false;
        if (val is int || val is long || val is short || val is byte || val is sbyte
            || val is uint || val is ulong || val is ushort
            || val is decimal || val is double || val is float) {
            try {
                value = Convert.ToInt64(val, CultureInfo.InvariantCulture);
                return true;
            } catch {
                return false;
            }
        }
        return false;
    }

    private static void ExtractUsageUpdate(
        IDictionary<string, object> upd,
        out bool hasUsed,
        out long usedVal,
        out bool hasSize,
        out long sizeVal
    ) {
        hasUsed = false;
        usedVal = 0;
        hasSize = false;
        sizeVal = 0;
        if (upd == null) return;
        hasUsed = TryGetLong(upd, "used", out usedVal);
        hasSize = TryGetLong(upd, "size", out sizeVal);
        if (!hasUsed || !hasSize) {
            IDictionary<string, object> nested = GetDict(upd, "usage");
            if (nested != null) {
                if (!hasUsed) hasUsed = TryGetLong(nested, "used", out usedVal);
                if (!hasSize) hasSize = TryGetLong(nested, "size", out sizeVal);
            }
        }
    }

    private static IDictionary<string, object> GetDict(IDictionary<string, object> dict, string key) {
        if (dict == null) return null;
        object val;
        if (!dict.TryGetValue(key, out val) || val == null) return null;
        return val as IDictionary<string, object>;
    }

    private static List<string> GetStringList(IDictionary<string, object> dict, string key) {
        List<string> list = new List<string>();
        if (dict == null) return list;
        object val;
        if (!dict.TryGetValue(key, out val) || val == null) return list;
        IEnumerable en = val as IEnumerable;
        if (en == null || val is string) return list;
        foreach (object item in en) {
            if (item == null) continue;
            string s = Convert.ToString(item, CultureInfo.InvariantCulture).Trim();
            if (!string.IsNullOrEmpty(s)) list.Add(s);
        }
        return list;
    }

    private static List<object> GetObjectList(IDictionary<string, object> dict, string key) {
        List<object> list = new List<object>();
        if (dict == null) return list;
        object val;
        if (!dict.TryGetValue(key, out val) || val == null) return list;
        IEnumerable en = val as IEnumerable;
        if (en == null || val is string) return list;
        foreach (object item in en) {
            if (item != null) list.Add(item);
        }
        return list;
    }
}
'@
}

function Get-AgyAcpPipeName {
    param(
        [string]$SlotId = "",
        [string]$UserName = ""
    )
    $rawSlot = if ([string]::IsNullOrWhiteSpace($SlotId)) { "default" } else { $SlotId.Trim() }
    $rawUser = if (-not [string]::IsNullOrWhiteSpace($UserName)) {
        $UserName.Trim()
    } elseif (-not [string]::IsNullOrWhiteSpace([Environment]::UserName)) {
        [Environment]::UserName.Trim()
    } elseif (-not [string]::IsNullOrWhiteSpace($env:USERNAME)) {
        $env:USERNAME.Trim()
    } else {
        "user"
    }
    $safeSlot = $rawSlot -replace '[^A-Za-z0-9_-]', '_'
    $safeUser = $rawUser -replace '[^A-Za-z0-9_-]', '_'
    return ("samjil-agy-acp-{0}-{1}" -f $safeSlot, $safeUser)
}

function Test-AgyAcpSlashPrompt {
    param(
        [string]$Text = ""
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $trimmed = $Text.TrimStart()
    return [bool]($trimmed -match '^/[A-Za-z]')
}

function Resolve-AgyAcpTurnFailure {
    param(
        $RpcError = $null,
        [string]$StderrTail = "",
        [string]$StopReason = "",
        [string]$Answer = "",
        [int]$ToolCallCount = 0,
        [int]$OutputTokens = -1
    )

    if (-not (Get-Command Test-AgyQuotaExhaustedError -ErrorAction SilentlyContinue)) {
        $modelsLib = if ($script:AgyAcpScriptDir) { Join-Path $script:AgyAcpScriptDir "agy-models.ps1" } else { "" }
        if ($modelsLib -and (Test-Path -LiteralPath $modelsLib -PathType Leaf)) {
            . $modelsLib
        }
    }

    $rpcCode = $null
    $rpcMsg = ""
    $hasRpcError = $false
    if ($null -ne $RpcError) {
        if ($RpcError -is [string]) {
            $rpcMsg = $RpcError.Trim()
            $hasRpcError = (-not [string]::IsNullOrWhiteSpace($rpcMsg))
        } elseif ($RpcError -is [System.Collections.IDictionary]) {
            foreach ($ck in @("code", "Code")) {
                if ($RpcError.Contains($ck) -and $null -ne $RpcError[$ck]) {
                    try { $rpcCode = [int]$RpcError[$ck] } catch { $rpcCode = $null }
                    break
                }
            }
            foreach ($mk in @("message", "Message")) {
                if ($RpcError.Contains($mk) -and $null -ne $RpcError[$mk]) {
                    $rpcMsg = ([string]$RpcError[$mk]).Trim()
                    break
                }
            }
            $hasRpcError = (-not [string]::IsNullOrWhiteSpace($rpcMsg)) -or ($null -ne $rpcCode -and $rpcCode -ne 0)
        } else {
            foreach ($ck in @("code", "Code")) {
                $cp = $RpcError.PSObject.Properties[$ck]
                if ($null -ne $cp -and $null -ne $cp.Value) {
                    try { $rpcCode = [int]$cp.Value } catch { $rpcCode = $null }
                    break
                }
            }
            foreach ($mk in @("message", "Message")) {
                $mp = $RpcError.PSObject.Properties[$mk]
                if ($null -ne $mp -and $null -ne $mp.Value) {
                    $rpcMsg = ([string]$mp.Value).Trim()
                    break
                }
            }
            $hasRpcError = (-not [string]::IsNullOrWhiteSpace($rpcMsg)) -or ($null -ne $rpcCode -and $rpcCode -ne 0)
        }
    }

    $normStop = ([string]$StopReason).Trim().ToLowerInvariant()
    $stderrClean = ([string]$StderrTail).Trim()

    # 1) 오류 응답 계층 (JSON-RPC error 또는 stop_reason == "error")
    if ($hasRpcError -or $normStop -eq "error") {
        $rpcHeader = if ($null -ne $rpcCode -and $rpcMsg) {
            "[$rpcCode] $rpcMsg"
        } elseif ($rpcMsg) {
            $rpcMsg
        } elseif ($null -ne $rpcCode) {
            "[$rpcCode]"
        } else {
            ""
        }
        $combined = if ($rpcHeader -and $stderrClean) {
            "$rpcHeader`n$stderrClean"
        } elseif ($rpcHeader) {
            $rpcHeader
        } else {
            $stderrClean
        }

        $stderrOneLine = if ($stderrClean) {
            $flat = ($stderrClean -replace '\r?\n', ' | ').Trim()
            if ($flat.Length -gt 300) { $flat.Substring(0, 300) + "..." } else { $flat }
        } else {
            ""
        }
        $detail = if ($rpcHeader -and $stderrOneLine) {
            "$rpcHeader (stderr: $stderrOneLine)"
        } elseif ($rpcHeader) {
            $rpcHeader
        } elseif ($stderrOneLine) {
            "stderr: $stderrOneLine"
        } else {
            "ACP error"
        }

        if (Test-AgyQuotaExhaustedError $combined) {
            return @{ Kind = "quota_exhausted"; Reason = "rpc_quota_exhausted"; Detail = $detail }
        }
        if (Test-AgyAuthExpiredError $combined) {
            return @{ Kind = "auth_expired"; Reason = "rpc_auth_expired"; Detail = $detail }
        }
        if (Test-AgyUnavailableError $combined) {
            return @{ Kind = "unavailable"; Reason = "rpc_unavailable"; Detail = $detail }
        }
        return @{ Kind = "unknown_error"; Reason = "rpc_unknown_error"; Detail = $detail }
    }

    # 2) end_turn 본문 검사 계층 (문서 7.6의 조건을 모두 충족할 때만)
    # OutputTokens 임계는 실측 필요(추측으로 고정하지 않고 현재 판정 조건에서 제외).
    $null = $OutputTokens
    if ($normStop -eq "end_turn" -and $ToolCallCount -eq 0) {
        $trimmedAns = ([string]$Answer).Trim()
        if ($trimmedAns.Length -gt 0 -and $trimmedAns.Length -le $script:AgyAcpEndTurnMaxErrorChars) {
            # 본문은 모델 출력이라 사용자 질문으로 유도될 수 있다("401 은 무슨 뜻?" 같은 짧은 답).
            # 실측된 한도 문구(Individual quota reached · RESOURCE_EXHAUSTED)만 접두어 없이 받고,
            # 나머지 일반 문구는 "Error:" 접두어가 있는 오류 줄 모양일 때만 판정한다.
            if ($trimmedAns -match '^(?i)(?:(?:API\s+)?Error\s*:\s*)?(?:Individual quota reached|RESOURCE_EXHAUSTED)' -or
                $trimmedAns -match '^(?i)(?:API\s+)?Error\s*:\s*quota (?:exceeded|reached|exhausted)') {
                return @{ Kind = "quota_exhausted"; Reason = "end_turn_quota_text"; Detail = $trimmedAns }
            }
            if ($trimmedAns -match '^(?i)(?:API\s+)?Error\s*:\s*(?:(?:HTTP\s+)?(?:401|403)\b|unauthenticated\b|unauthorized\b|invalid.?credential|credential.{0,20}missing|login required|not logged in|oauth.{0,20}(?:fail|expired|missing)|token.?expired|permission_denied|authentication failed)') {
                return @{ Kind = "auth_expired"; Reason = "end_turn_auth_text"; Detail = $trimmedAns }
            }
        }
    }

    return @{ Kind = "none"; Reason = ""; Detail = "" }
}

function Split-AgyAcpPromptAttachments {
    param(
        [string]$Prompt = "",
        [string]$AttachmentRoot = ""
    )
    if ([string]::IsNullOrEmpty($Prompt)) {
        return @{
            Text       = ""
            ImagePaths = @()
        }
    }

    $rootPrefix = ""
    if (-not [string]::IsNullOrWhiteSpace($AttachmentRoot)) {
        try {
            $rootPrefix = [System.IO.Path]::GetFullPath($AttachmentRoot).TrimEnd('\', '/') + '\'
        } catch {
            $rootPrefix = ""
        }
    }

    $allowedExts = @(".png", ".jpg", ".jpeg", ".gif", ".webp")
    $nl = if ($Prompt.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [regex]::Split($Prompt, "\r?\n")

    $keptLines  = New-Object System.Collections.Generic.List[string]
    $imagePaths = New-Object System.Collections.Generic.List[string]

    $i = 0
    while ($i -lt $lines.Length) {
        $line = [string]$lines[$i]
        if ($line.TrimStart().StartsWith("[첨부 이미지")) {
            $i++
            while ($i -lt $lines.Length -and ([string]$lines[$i]) -match '^\s*-\s+(.+)$') {
                $rawPath = $Matches[1].Trim()
                if ($rootPrefix -and $rawPath) {
                    try {
                        if ([System.IO.Path]::IsPathRooted($rawPath)) {
                            $fullPath = [System.IO.Path]::GetFullPath($rawPath)
                            if ($fullPath.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                                $ext = [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()
                                if ($allowedExts -contains $ext) {
                                    [void]$imagePaths.Add($fullPath)
                                }
                            }
                        }
                    } catch {
                        # 잘못된 경로는 버린다
                    }
                }
                $i++
            }
            if ($i -lt $lines.Length -and [string]::IsNullOrWhiteSpace([string]$lines[$i])) {
                $i++
            }
            continue
        }
        [void]$keptLines.Add($line)
        $i++
    }

    return @{
        Text       = ($keptLines.ToArray() -join $nl)
        ImagePaths = @($imagePaths.ToArray())
    }
}

function ConvertTo-AgyAcpImageBlock {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "이미지 파일을 찾을 수 없습니다: $Path"
    }
    $ext = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    $mime = switch ($ext) {
        ".png"  { "image/png" }
        ".jpg"  { "image/jpeg" }
        ".jpeg" { "image/jpeg" }
        ".gif"  { "image/gif" }
        ".webp" { "image/webp" }
        default { throw "지원하지 않는 이미지 확장자입니다: $ext" }
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    return @{
        type     = "image"
        mimeType = $mime
        data     = [Convert]::ToBase64String($bytes)
    }
}

function Start-AgyAcpHost {
    param(
        [Parameter(Mandatory = $true)][string]$PipeName,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Arguments = "",
        [string]$WorkingDirectory = "",
        [string]$LogPath = "",
        [int]$IdleMinutes = 15,
        [int]$CancelGraceSec = 10,
        [string]$CommandsFilePath = "",
        [string]$SlotId = "",
        [string]$AgyVersion = "",
        [switch]$SkipPermissions,
        [int]$MaxConcurrentTurns = $script:AgyAcpDefaultMaxConcurrent,
        [int]$MaxDelegateTurns = $script:AgyAcpDefaultMaxDelegate
    )

    Ensure-AgyAcpTypesLoaded
    $effectiveArgs = if ($PSBoundParameters.ContainsKey('Arguments')) {
        $Arguments
    } elseif ($SkipPermissions) {
        "acp --dangerously-skip-permissions"
    } else {
        "acp"
    }
    $acpHost = New-Object AgyAcpHostV1(
        $PipeName,
        $FilePath,
        $effectiveArgs,
        $WorkingDirectory,
        $LogPath,
        $IdleMinutes,
        $CancelGraceSec,
        $MaxConcurrentTurns,
        $MaxDelegateTurns
    )
    $acpHost.SkipPermissions = [bool]$SkipPermissions
    if (-not [string]::IsNullOrWhiteSpace($CommandsFilePath)) { $acpHost.CommandsFilePath = $CommandsFilePath }
    if (-not [string]::IsNullOrWhiteSpace($SlotId)) { $acpHost.SlotId = $SlotId }
    if (-not [string]::IsNullOrWhiteSpace($AgyVersion)) { $acpHost.AgyVersion = $AgyVersion }
    $acpHost.Start()
    return $acpHost
}

function Get-AgyAcpCommandList {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Arguments = "acp --dangerously-skip-permissions",
        [int]$TimeoutSec = 20
    )

    Ensure-AgyAcpTypesLoaded

    $out = @{
        Ok       = $false
        Commands = @()
        Error    = ""
    }

    if ([string]::IsNullOrWhiteSpace($FilePath)) {
        $out.Error = "FilePath is required"
        return $out
    }

    $timeoutMs = if ($TimeoutSec -gt 0) { $TimeoutSec * 1000 } else { 20000 }
    $probeCwd = Join-Path ([System.IO.Path]::GetTempPath()) ("agy-acp-probe-" + [Guid]::NewGuid().ToString("N"))
    [void][System.IO.Directory]::CreateDirectory($probeCwd)

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $proc = $null
    $job = [IntPtr]::Zero
    $pendingRead = $null

    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $FilePath
        $psi.Arguments = $Arguments
        $psi.WorkingDirectory = $probeCwd
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = $utf8NoBom
        $psi.StandardErrorEncoding = $utf8NoBom

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        if (-not $proc.Start()) {
            $out.Error = "Failed to start ACP probe process"
            return $out
        }

        $job = [AgyAcpNativeV1]::CreateJobObjectW([IntPtr]::Zero, $null)
        if ($job -ne [IntPtr]::Zero) {
            $info = New-Object AgyAcpNativeV1+JOBOBJECT_EXTENDED_LIMIT_INFORMATION
            $info.BasicLimitInformation.LimitFlags = [AgyAcpNativeV1]::JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            $len = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf([type][AgyAcpNativeV1+JOBOBJECT_EXTENDED_LIMIT_INFORMATION])
            if (-not [AgyAcpNativeV1]::SetInformationJobObject($job, [AgyAcpNativeV1]::JobObjectExtendedLimitInformation, [ref]$info, $len)) {
                [void][AgyAcpNativeV1]::CloseHandle($job)
                $job = [IntPtr]::Zero
            } elseif (-not [AgyAcpNativeV1]::AssignProcessToJobObject($job, $proc.Handle)) {
                [void][AgyAcpNativeV1]::CloseHandle($job)
                $job = [IntPtr]::Zero
            }
        }

        try { $proc.BeginErrorReadLine() } catch {}

        $writeLine = {
            param([string]$jsonLine)
            $bytes = $utf8NoBom.GetBytes($jsonLine + "`n")
            $bs = $proc.StandardInput.BaseStream
            $bs.Write($bytes, 0, $bytes.Length)
            $bs.Flush()
        }

        $initMsg = @{
            jsonrpc = "2.0"
            id      = 1
            method  = "initialize"
            params  = @{
                protocolVersion    = 1
                clientCapabilities = @{
                    fs       = @{ readTextFile = $false; writeTextFile = $false }
                    terminal = $false
                }
            }
        }
        & $writeLine (ConvertTo-Json -InputObject $initMsg -Depth 6 -Compress)

        $deadline = [datetime]::UtcNow.AddMilliseconds($timeoutMs)
        $sessionNewSent = $false

        while ([datetime]::UtcNow -lt $deadline) {
            if ($null -eq $pendingRead) {
                $pendingRead = $proc.StandardOutput.ReadLineAsync()
            }
            $remainMs = [int]($deadline - [datetime]::UtcNow).TotalMilliseconds
            if ($remainMs -le 0) { break }
            $waitChunk = [Math]::Min($remainMs, 150)
            if (-not $pendingRead.Wait($waitChunk)) { continue }

            $line = $pendingRead.Result
            $pendingRead = $null
            if ($null -eq $line) {
                $out.Error = "ACP probe process closed stdout before available_commands_update"
                break
            }
            if ($line.Length -gt 0 -and $line[0] -eq [char]0xFEFF) {
                $line = $line.Substring(1)
            }
            if ([string]::IsNullOrWhiteSpace($line)) { continue }

            $obj = $null
            try { $obj = [AgyAcpJsonV1]::Deserialize($line) } catch { continue }
            if ($null -eq $obj -or -not ($obj -is [System.Collections.IDictionary])) { continue }

            $hasMethod = $obj.ContainsKey("method") -and -not [string]::IsNullOrEmpty([string]$obj["method"])
            $hasId = $obj.ContainsKey("id") -and $null -ne $obj["id"]

            if ($hasId -and -not $hasMethod) {
                $idStr = [string]$obj["id"]
                if ($obj.ContainsKey("error") -and $null -ne $obj["error"]) {
                    $errDict = $obj["error"]
                    $errMsg = if ($errDict -is [System.Collections.IDictionary] -and $errDict.ContainsKey("message")) { [string]$errDict["message"] } else { [string]$errDict }
                    $out.Error = "ACP RPC error (id=$idStr): $errMsg"
                    break
                }
                if ($idStr -eq "1" -and -not $sessionNewSent) {
                    $sessionNewSent = $true
                    $newMsg = @{
                        jsonrpc = "2.0"
                        id      = 2
                        method  = "session/new"
                        params  = @{
                            cwd        = $probeCwd
                            mcpServers = @()
                        }
                    }
                    & $writeLine (ConvertTo-Json -InputObject $newMsg -Depth 6 -Compress)
                }
                continue
            }

            if ($hasMethod -and ([string]$obj["method"]) -eq "session/update") {
                $prms = if ($obj.ContainsKey("params")) { $obj["params"] } else { $null }
                if ($null -eq $prms -or -not ($prms -is [System.Collections.IDictionary])) { continue }
                $upd = if ($prms.ContainsKey("update")) { $prms["update"] } else { $null }
                if ($null -eq $upd -or -not ($upd -is [System.Collections.IDictionary])) { continue }
                $kind = if ($upd.ContainsKey("sessionUpdate")) { [string]$upd["sessionUpdate"] } else { "" }
                if ($kind -eq "available_commands_update") {
                    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
                    $cmdList = New-Object System.Collections.ArrayList
                    $rawCmds = if ($upd.ContainsKey("availableCommands")) { $upd["availableCommands"] } else { $null }
                    if ($null -ne $rawCmds -and ($rawCmds -is [System.Collections.IEnumerable]) -and -not ($rawCmds -is [string])) {
                        foreach ($item in $rawCmds) {
                            if ($null -eq $item -or -not ($item -is [System.Collections.IDictionary])) { continue }
                            $cName = if ($item.ContainsKey("name") -and $null -ne $item["name"]) { ([string]$item["name"]).Trim().TrimStart('/') } else { "" }
                            if ([string]::IsNullOrWhiteSpace($cName)) { continue }
                            if (-not $seen.Add($cName)) { continue }
                            $cDesc = if ($item.ContainsKey("description") -and $null -ne $item["description"]) { ([string]$item["description"]).Trim() } else { "" }
                            [void]$cmdList.Add([ordered]@{
                                name        = $cName
                                description = $cDesc
                            })
                        }
                    }
                    $sorted = @($cmdList | Sort-Object -Property @{ Expression = { $_.name } })
                    $out.Ok = $true
                    $out.Commands = $sorted
                    $out.Error = ""
                    break
                }
            }
        }

        if (-not $out.Ok -and [string]::IsNullOrWhiteSpace($out.Error)) {
            $out.Error = "ACP probe timed out (${TimeoutSec}s)"
        }
    } catch {
        $out.Ok = $false
        $out.Error = $_.Exception.Message
    } finally {
        if ($null -ne $proc) {
            try { $proc.StandardInput.BaseStream.Close() } catch {}
        }
        if ($job -ne [IntPtr]::Zero) {
            try { [void][AgyAcpNativeV1]::TerminateJobObject($job, 1) } catch {}
            try { [void][AgyAcpNativeV1]::CloseHandle($job) } catch {}
        }
        if ($null -ne $proc) {
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
            try { [void]$proc.WaitForExit(3000) } catch {}
            try { $proc.Dispose() } catch {}
        }
        if ($null -ne $pendingRead) {
            try {
                [void]$pendingRead.ContinueWith([Action[System.Threading.Tasks.Task]]{ param($t) $null = $t.Exception }, [System.Threading.Tasks.TaskContinuationOptions]::OnlyOnFaulted)
            } catch {}
        }
        if (Test-Path -LiteralPath $probeCwd) {
            Remove-Item -LiteralPath $probeCwd -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    return $out
}

function Invoke-AgyAcpTurn {
    param(
        [Parameter(Mandatory = $true)][string]$PipeName,
        [string]$TaskId = "",
        [string]$Prompt = "",
        [string[]]$ImagePaths = @(),
        [string]$Cwd = "",
        [string]$ConversationId = "",
        [string[]]$ModelChain = @(),
        [string]$CancelMarkerPath = "",
        [int]$InactivitySec = 300,
        [int]$HardTimeoutSec = 3600,
        [scriptblock]$OnProgress = $null,
        [string]$ExpectedServerSid = "",
        [string]$Origin = "chat",
        [string]$ResumeContext = ""
    )

    Ensure-AgyAcpTypesLoaded

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $result = @{
        Success         = $false
        Response        = $null
        RawJson         = $null
        ModelUsed       = $null
        Attempts        = 0
        TriedModels     = @()
        InTok           = $null
        OutTok          = $null
        ThinkTok        = $null
        TotTok          = $null
        AgyDuration     = $null
        ElapsedSec      = 0
        ErrorMessage    = $null
        ConversationId  = if ($ConversationId) { $ConversationId } else { $null }
        SessionRenewed  = $false
        StdErr          = ""
        Tier            = ""
        AskCount        = 0
        Blocked         = $false
        TimedOutReason  = ""
        HostUnavailable   = $false
        HostBusy          = $false
        Usage             = $null
        StopReason        = ""
        PermissionDenials = @()
        ContextUsedBefore = $null
        ContextUsedAfter  = $null
        ContextSize       = $null
        RpcErrorCode      = $null
        RpcErrorMessage   = $null
        StderrTail        = ""
        ToolCallCount     = 0
    }

    if ($CancelMarkerPath -and (Test-Path -LiteralPath $CancelMarkerPath -PathType Leaf)) {
        $sw.Stop()
        $result.ElapsedSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)
        $result.StopReason = "cancelled"
        $result.TimedOutReason = "cancel"
        $result.ErrorMessage = "실행 시작 전 취소 표식이 감지되었습니다."
        return $result
    }

    $imgMimes = New-Object 'System.Collections.Generic.List[string]'
    $imgDatas = New-Object 'System.Collections.Generic.List[string]'
    try {
        foreach ($imgPath in @($ImagePaths)) {
            if ([string]::IsNullOrWhiteSpace([string]$imgPath)) { continue }
            $blk = ConvertTo-AgyAcpImageBlock -Path ([string]$imgPath)
            [void]$imgMimes.Add([string]$blk.mimeType)
            [void]$imgDatas.Add([string]$blk.data)
        }
    } catch {
        $sw.Stop()
        $result.ElapsedSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)
        $result.ErrorMessage = "첨부 이미지 준비 실패: $($_.Exception.Message)"
        return $result
    }

    $modelsList = New-Object 'System.Collections.Generic.List[string]'
    foreach ($m in @($ModelChain)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$m)) {
            [void]$modelsList.Add(([string]$m).Trim())
        }
    }

    $client = New-Object AgyAcpPipeClientV1
    $triedList = New-Object 'System.Collections.Generic.List[string]'
    $permDenialsList = New-Object 'System.Collections.Generic.List[object]'
    $promptStarted = $false
    $curSessionId = if ($ConversationId) { $ConversationId } else { "" }
    $curModel = ""

    try {
        $resolvedExpectedSid = $ExpectedServerSid
        if ([string]::IsNullOrWhiteSpace($resolvedExpectedSid)) {
            try {
                $resolvedExpectedSid = [AgyAcpPipeSecurity]::GetCurrentUserSid()
            } catch {
                $resolvedExpectedSid = ""
            }
        } else {
            $resolvedExpectedSid = $resolvedExpectedSid.Trim()
        }

        try {
            $client.Connect($PipeName, 1500, $resolvedExpectedSid)
        } catch {
            $ex = $_.Exception
            $inner = if ($ex -and $ex.InnerException) { $ex.InnerException } else { $ex }
            $isOwnerMismatch = ($ex -is [AgyAcpPipeOwnerMismatchException]) -or ($inner -is [AgyAcpPipeOwnerMismatchException])
            $result.HostUnavailable = $true
            if ($isOwnerMismatch) {
                $result.ErrorMessage = "ACP 호스트 파이프의 소유자가 예상과 다릅니다(연결 거부)"
                $detail = if ($inner -and $inner.Message) { $inner.Message } else { "" }
                $warnMsg = if ($detail) {
                    "ACP 호스트 파이프의 소유자가 예상과 다릅니다(연결 거부): pipe=$PipeName ($detail)"
                } else {
                    "ACP 호스트 파이프의 소유자가 예상과 다릅니다(연결 거부): pipe=$PipeName"
                }
                if (Get-Command Log -CommandType Function -ErrorAction SilentlyContinue) {
                    try { Log "[WARN] $warnMsg" } catch {}
                } else {
                    Write-Warning $warnMsg
                }
            } else {
                $errDetail = if ($inner -and $inner.Message) { $inner.Message } else { $_.Exception.Message }
                $result.ErrorMessage = "ACP 호스트 연결 실패($PipeName): $errDetail"
            }
            return $result
        }

        $reqJson = [AgyAcpJsonV1]::BuildTurnRequest(
            [string]$TaskId,
            [string]$ConversationId,
            [string]$Cwd,
            [string[]]$modelsList.ToArray(),
            [string]$Prompt,
            [string[]]$imgMimes.ToArray(),
            [string[]]$imgDatas.ToArray(),
            [string]$Origin,
            [string]$ResumeContext
        )
        try {
            $client.SendLine($reqJson)
        } catch {
            $result.HostUnavailable = $true
            $result.ErrorMessage = "ACP 호스트 요청 전송 실패: $($_.Exception.Message)"
            return $result
        }

        $lastEventUtc = [datetime]::UtcNow
        $cancelSent = $false
        $cancelReason = ""
        $cancelSentUtc = [datetime]::MinValue
        $gotDone = $false

        while (-not $gotDone) {
            if (-not $cancelSent) {
                $nowUtc = [datetime]::UtcNow
                if ($CancelMarkerPath -and (Test-Path -LiteralPath $CancelMarkerPath -PathType Leaf)) {
                    $cancelSent = $true
                    $cancelReason = "cancel"
                    $cancelSentUtc = $nowUtc
                } elseif ($InactivitySec -gt 0 -and ($nowUtc - $lastEventUtc).TotalSeconds -ge $InactivitySec) {
                    $cancelSent = $true
                    $cancelReason = "inactivity"
                    $cancelSentUtc = $nowUtc
                } elseif ($HardTimeoutSec -gt 0 -and $sw.Elapsed.TotalSeconds -ge $HardTimeoutSec) {
                    $cancelSent = $true
                    $cancelReason = "hard"
                    $cancelSentUtc = $nowUtc
                }
                if ($cancelSent) {
                    try { $client.SendLine([AgyAcpJsonV1]::BuildCancelRequest()) } catch {}
                }
            } elseif (([datetime]::UtcNow - $cancelSentUtc).TotalSeconds -ge 25) {
                $result.Success = $false
                $result.StopReason = "cancelled"
                $result.TimedOutReason = $cancelReason
                $result.ErrorMessage = "ACP 취소 응답 대기 시간 초과"
                break
            }

            $line = $null
            $eof = $false
            $hasLine = $client.TryReadLine(200, [ref]$line, [ref]$eof)
            if ($eof) {
                if (-not $gotDone) {
                    $result.Success = $false
                    if ($cancelSent) {
                        $result.StopReason = "cancelled"
                        $result.TimedOutReason = $cancelReason
                        $result.ErrorMessage = "ACP 호스트 연결이 취소 중 종료되었습니다."
                    } else {
                        $result.HostUnavailable = (-not $promptStarted)
                        $result.ErrorMessage = "ACP 호스트 파이프 연결이 예기치 않게 끊겼습니다."
                    }
                }
                break
            }
            if (-not $hasLine) { continue }
            if ([string]::IsNullOrWhiteSpace($line)) { continue }

            $lastEventUtc = [datetime]::UtcNow
            $evObj = $null
            try { $evObj = [AgyAcpJsonV1]::Deserialize($line) } catch { continue }
            if ($null -eq $evObj -or -not ($evObj -is [System.Collections.IDictionary])) { continue }

            $evType = if ($evObj.ContainsKey("ev")) { [string]$evObj["ev"] } else { "" }
            switch ($evType) {
                "session" {
                    if ($evObj.ContainsKey("session_id") -and $null -ne $evObj["session_id"]) {
                        $curSessionId = [string]$evObj["session_id"]
                        $result.ConversationId = $curSessionId
                    }
                    if ($evObj.ContainsKey("renewed") -and $null -ne $evObj["renewed"]) {
                        $result.SessionRenewed = [bool]$evObj["renewed"]
                    }
                    if ($null -ne $OnProgress) {
                        try { & $OnProgress @{ Kind = "session"; SessionId = $curSessionId; Model = $curModel } } catch {}
                    }
                }

                "model" {
                    $mName = if ($evObj.ContainsKey("model") -and $null -ne $evObj["model"]) { [string]$evObj["model"] } else { "" }
                    $mOk = if ($evObj.ContainsKey("ok") -and $null -ne $evObj["ok"]) { [bool]$evObj["ok"] } else { $false }
                    if ($mName) {
                        [void]$triedList.Add($mName)
                        $result.Attempts = $triedList.Count
                    }
                    if ($mOk) {
                        $curModel = $mName
                        $result.ModelUsed = $mName
                        if ($null -ne $OnProgress) {
                            try { & $OnProgress @{ Kind = "model"; SessionId = $curSessionId; Model = $curModel } } catch {}
                        }
                    }
                }

                "started" {
                    $promptStarted = $true
                    if ($null -ne $OnProgress) {
                        try { & $OnProgress @{ Kind = "started"; SessionId = $curSessionId; Model = $curModel } } catch {}
                    }
                }

                "activity" {
                    $aKind = if ($evObj.ContainsKey("kind") -and $null -ne $evObj["kind"]) { [string]$evObj["kind"] } else { "activity" }
                    if ($aKind -eq "tool_call") {
                        $result.ToolCallCount++
                    }
                    if ($null -ne $OnProgress) {
                        $prog = @{ Kind = $aKind; SessionId = $curSessionId; Model = $curModel }
                        if ($evObj.ContainsKey("text") -and $null -ne $evObj["text"]) {
                            $prog["Text"] = [string]$evObj["text"]
                        }
                        if ($evObj.ContainsKey("toolCallId") -and $null -ne $evObj["toolCallId"]) {
                            $prog["ToolCallId"] = [string]$evObj["toolCallId"]
                        }
                        if ($evObj.ContainsKey("title") -and $null -ne $evObj["title"]) {
                            $prog["Title"] = [string]$evObj["title"]
                        }
                        if ($evObj.ContainsKey("toolKind") -and $null -ne $evObj["toolKind"]) {
                            $prog["ToolKind"] = [string]$evObj["toolKind"]
                        }
                        if ($evObj.ContainsKey("status") -and $null -ne $evObj["status"]) {
                            $prog["Status"] = [string]$evObj["status"]
                        }
                        try { & $OnProgress $prog } catch {}
                    }
                }

                "permission" {
                    $pToolKind = if ($evObj.ContainsKey("toolKind") -and $null -ne $evObj["toolKind"]) { [string]$evObj["toolKind"] } else { "" }
                    $pTitle    = if ($evObj.ContainsKey("title") -and $null -ne $evObj["title"]) { [string]$evObj["title"] } else { "" }
                    $pOutcome  = if ($evObj.ContainsKey("outcome") -and $null -ne $evObj["outcome"]) { [string]$evObj["outcome"] } else { "" }
                    [void]$permDenialsList.Add(@{
                        ToolKind = $pToolKind
                        Title    = $pTitle
                        Outcome  = $pOutcome
                    })
                    if ($null -ne $OnProgress) {
                        try {
                            & $OnProgress @{
                                Kind      = "permission_denied"
                                ToolKind  = $pToolKind
                                Title     = $pTitle
                                Outcome   = $pOutcome
                                SessionId = $curSessionId
                                Model     = $curModel
                            }
                        } catch {}
                    }
                }

                "usage" {
                    $uUsed  = if ($evObj.ContainsKey("used") -and $null -ne $evObj["used"]) { [int64]$evObj["used"] } else { $null }
                    $uSize  = if ($evObj.ContainsKey("size") -and $null -ne $evObj["size"]) { [int64]$evObj["size"] } else { $null }
                    $uPhase = if ($evObj.ContainsKey("phase") -and $null -ne $evObj["phase"]) { [string]$evObj["phase"] } else { "" }
                    if ($null -ne $uUsed) {
                        if ($uPhase -eq "before") {
                            if ($null -eq $result.ContextUsedBefore) {
                                $result.ContextUsedBefore = $uUsed
                            }
                        } elseif ($uPhase -eq "turn") {
                            $result.ContextUsedAfter = $uUsed
                        }
                    }
                    if ($null -ne $uSize) {
                        $result.ContextSize = $uSize
                    }
                    if ($null -ne $OnProgress) {
                        try {
                            & $OnProgress @{
                                Kind      = "usage"
                                Used      = $uUsed
                                Size      = $uSize
                                Phase     = $uPhase
                                SessionId = $curSessionId
                                Model     = $curModel
                            }
                        } catch {}
                    }
                }

                "done" {
                    $gotDone = $true
                    $result.RawJson = $line
                    $stopReason = if ($evObj.ContainsKey("stop_reason") -and $null -ne $evObj["stop_reason"]) { [string]$evObj["stop_reason"] } else { "" }
                    $result.StopReason = $stopReason
                    $result.Response = if ($evObj.ContainsKey("text") -and $null -ne $evObj["text"]) { [string]$evObj["text"] } else { "" }

                    if ($evObj.ContainsKey("host_unavailable") -and $null -ne $evObj["host_unavailable"]) {
                        $result.HostUnavailable = [bool]$evObj["host_unavailable"]
                    }
                    if ($evObj.ContainsKey("host_busy") -and $null -ne $evObj["host_busy"]) {
                        $result.HostBusy = [bool]$evObj["host_busy"]
                    }

                    if ($evObj.ContainsKey("stderr_tail") -and $null -ne $evObj["stderr_tail"]) {
                        $result.StderrTail = [string]$evObj["stderr_tail"]
                        if ([string]::IsNullOrEmpty($result.StdErr) -and -not [string]::IsNullOrEmpty($result.StderrTail)) {
                            $result.StdErr = $result.StderrTail
                        }
                    }

                    $errObj = if ($evObj.ContainsKey("error")) { $evObj["error"] } else { $null }
                    $errMsg = $null
                    if ($null -ne $errObj) {
                        if ($errObj -is [System.Collections.IDictionary]) {
                            if ($errObj.ContainsKey("code") -and $null -ne $errObj["code"]) {
                                try { $result.RpcErrorCode = [int]$errObj["code"] } catch { $result.RpcErrorCode = $null }
                                if ($result.RpcErrorCode -eq [AgyAcpHostV1]::ErrorCodeHostBusy) {
                                    $result.HostBusy = $true
                                }
                            }
                            $eCode = if ($errObj.ContainsKey("code")) { [string]$errObj["code"] } else { "" }
                            $eText = if ($errObj.ContainsKey("message")) { [string]$errObj["message"] } else { "" }
                            if ($eText) { $result.RpcErrorMessage = $eText }
                            $errMsg = if ($eCode -and $eText) { "[$eCode] $eText" } elseif ($eText) { $eText } else { $eCode }
                        } else {
                            $result.RpcErrorMessage = [string]$errObj
                            $errMsg = [string]$errObj
                        }
                    }

                    $usageRaw = if ($evObj.ContainsKey("usage")) { $evObj["usage"] } else { $null }
                    if ($null -ne $usageRaw -and $usageRaw -is [System.Collections.IDictionary]) {
                        $uHt = @{}
                        foreach ($uk in $usageRaw.Keys) {
                            $uHt[[string]$uk] = $usageRaw[$uk]
                        }
                        $result.Usage = $uHt
                        if ($uHt.ContainsKey("inputTokens") -and $null -ne $uHt["inputTokens"]) { $result.InTok = [int64]$uHt["inputTokens"] }
                        if ($uHt.ContainsKey("outputTokens") -and $null -ne $uHt["outputTokens"]) { $result.OutTok = [int64]$uHt["outputTokens"] }
                        if ($uHt.ContainsKey("thoughtTokens") -and $null -ne $uHt["thoughtTokens"]) { $result.ThinkTok = [int64]$uHt["thoughtTokens"] }
                        if ($uHt.ContainsKey("totalTokens") -and $null -ne $uHt["totalTokens"]) { $result.TotTok = [int64]$uHt["totalTokens"] }
                    }

                    if ($cancelSent) {
                        $result.TimedOutReason = $cancelReason
                        if (-not $result.StopReason -or $result.StopReason -eq "error") {
                            $result.StopReason = "cancelled"
                        }
                    } elseif ($stopReason -eq "cancelled") {
                        $result.TimedOutReason = "cancel"
                    }

                    if ($null -ne $errMsg) {
                        $result.ErrorMessage = $errMsg
                        $result.Success = $false
                    } elseif ($result.TimedOutReason -ne "" -or $stopReason -eq "cancelled" -or $stopReason -eq "error") {
                        $result.Success = $false
                        if (-not $result.ErrorMessage) {
                            if ($result.TimedOutReason -eq "inactivity") {
                                $result.ErrorMessage = "ACP 무활동 시간 초과(${InactivitySec}초)"
                            } elseif ($result.TimedOutReason -eq "hard") {
                                $result.ErrorMessage = "ACP 최대 대기 시간 초과(${HardTimeoutSec}초)"
                            } else {
                                $result.ErrorMessage = "ACP 턴이 취소되었습니다."
                            }
                        }
                    } else {
                        $result.Success = $true
                        $result.HostUnavailable = $false
                    }

                    if ($null -ne $OnProgress) {
                        try { & $OnProgress @{ Kind = "done"; SessionId = $curSessionId; Model = $curModel } } catch {}
                    }
                }
            }
        }
    } finally {
        try { $client.Dispose() } catch {}
        $sw.Stop()
        $elapsed = [math]::Round($sw.Elapsed.TotalSeconds, 2)
        $result.ElapsedSec = $elapsed
        $result.AgyDuration = $elapsed
        $result.TriedModels = @($triedList.ToArray())
        $result.PermissionDenials = @($permDenialsList.ToArray())
        if ($result.Attempts -eq 0 -and ($promptStarted -or $result.Success)) {
            $result.Attempts = 1
        }
    }

    return $result
}
