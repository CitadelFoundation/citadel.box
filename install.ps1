#Requires -Version 5.1
# Keep all state local even when the script is piped to Invoke-Expression.
& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    function Remaining {
        $left = 30000 - $clock.ElapsedMilliseconds
        if ($left -le 0) { throw 'Presenter deadline expired.' }
        return [int]$left
    }
    function Wait-Operation([Threading.Tasks.Task]$Task) {
        if (!$Task.Wait((Remaining))) { throw 'Presenter deadline expired.' }
        [void](Remaining)
    }

    function Read-Choice([IO.Stream]$Actions) {
        # Go emits one ASCII JSON line, including LF. Never accept a partial frame.
        $buffer = New-Object byte[] 65
        $used = 0
        do {
            $read = $Actions.ReadAsync($buffer, $used, $buffer.Length - $used)
            Wait-Operation $read
            if ($read.Result -eq 0) {
                throw 'Presenter choice required.'
            }
            $used += $read.Result
            if ($used -gt 64) { throw 'Invalid presenter action.' }
        } until ($buffer[$used - 1] -eq 10)
        $frame = [Text.Encoding]::ASCII.GetString($buffer, 0, $used)
        if ($frame -cmatch '\A\{"action":"(github|google|cancel)","type":"action"\}\n\z') {
            return $Matches[1]
        }
        throw 'Invalid presenter action.'
    }

    function Show-Chooser([string]$Path) {
        $child = New-Object Diagnostics.Process
        $start = $child.StartInfo
        $start.FileName = $Path
        $start.UseShellExecute = $false
        # Only events and actions use pipes. CONIN$ and stderr belong to the console.
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $false
        $start.EnvironmentVariables.Clear()
        $start.EnvironmentVariables['SystemRoot'] = [Environment]::GetFolderPath('Windows')
        $start.EnvironmentVariables['NO_COLOR'] = '1'
        $started = $false
        $modes = $null
        try {
            $modes = $leaseType::CaptureConsole()
            [void](Remaining)
            $started = $child.Start()
            if (!$started) { throw 'Presenter did not start.' }
            $events = $child.StandardInput.BaseStream
            $actions = $child.StandardOutput.BaseStream
            $choose = [Text.Encoding]::ASCII.GetBytes('{"type":"journey","step":"choose-provider"}' + [char]10)
            Wait-Operation ($events.WriteAsync($choose, 0, $choose.Length))
            Wait-Operation ($events.FlushAsync())
            $choice = Read-Choice $actions
            $reason = if ($choice -ceq 'cancel') { 'cancelled' } else { 'not-configured' }
            $refused = [Text.Encoding]::ASCII.GetBytes('{"type":"journey","step":"refused","reason":"' + $reason + '"}' + [char]10)
            Wait-Operation ($events.WriteAsync($refused, 0, $refused.Length))
            Wait-Operation ($events.FlushAsync())
            $events.Close()
            if (!$child.WaitForExit([Math]::Min(5000, (Remaining))) -or $child.ExitCode -ne 0) {
                throw 'Presenter failed to exit cleanly.'
            }
            $tail = $actions.ReadAsync((New-Object byte[] 1), 0, 1)
            Wait-Operation $tail
            if ($tail.Result -ne 0) { throw 'Multiple presenter actions.' }
            return $choice
        } finally {
            try {
                if ($started -and !$child.HasExited) {
                    $child.StandardInput.BaseStream.Close()
                    if (!$child.WaitForExit(1500)) {
                        $child.Kill()
                        if (!$child.WaitForExit(5000)) { throw 'Presenter exit unconfirmed.' }
                    }
                }
            } finally {
                try {
                    if ($started) {
                        if (!$child.HasExited) { throw 'Presenter exit unconfirmed.' }
                        if (!$modes.Restore()) { throw 'Presenter console restoration failed.' }
                    }
                } finally {
                    if ($modes) { $modes.Dispose() }
                    $child.Dispose()
                }
            }
        }
    }

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or [Console]::IsErrorRedirected) {
        throw 'Box requires an interactive Windows console.'
    }
    $user = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ([Security.Principal.WindowsPrincipal]::new($user).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run Box without elevation.'
    }
    switch ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()) {
        'Arm64' { $size = 3569152; $digest = '7e389eadc0e5fd51d76f8c76030ef874c9ed7e7433a375c94907a63d2a2e074c' }
        'X64'   { $size = 3683840; $digest = '5bef677110ffa51eae849a84beb820f7b2db024134482ed78e021ac2521bcd24' }
        default { throw 'Unsupported Windows architecture.' }
    }
    $root = [Environment]::GetFolderPath('LocalApplicationData')
    if ($root -notmatch '^[A-Za-z]:\\') { throw 'Local user storage required.' }
    # Compile a private type for this invocation. Never trust a type already
    # loaded in the PowerShell session receiving the pipe.
    $source = @'
using System;
using System.IO;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

public sealed class BoxFileLease : IDisposable {
    const uint Read = 0x80000000, Write = 0x40000000, Delete = 0x10000;
    const uint NoFollow = 0x00200000, Directory = 0x02000000;
    const uint ShareRead = 1, ShareAll = 7, CreateNew = 1, OpenExisting = 3;
    [StructLayout(LayoutKind.Sequential)]
    struct Info {
        public uint Attributes, CreatedLow, CreatedHigh, AccessLow, AccessHigh,
            WriteLow, WriteHigh, Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern SafeFileHandle ReOpenFile(SafeFileHandle file, uint access, uint share, uint flags);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle file, out Info info);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, ref int value, uint size);
    [DllImport("advapi32.dll", SetLastError=true)]
    static extern bool GetKernelObjectSecurity(SafeFileHandle file, uint parts, byte[] data, uint size, out uint needed);

    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetConsoleMode(SafeFileHandle handle, out uint mode);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool SetConsoleMode(SafeFileHandle handle, uint mode);

    // The event and action streams are pipes. Hold the console devices across
    // the child lifetime, including termination that bypasses its own cleanup.
    public static ConsoleModes CaptureConsole() { return new ConsoleModes(); }
    public sealed class ConsoleModes : IDisposable {
        readonly SafeFileHandle input, output;
        readonly uint inputMode, outputMode;
        internal ConsoleModes() {
            try {
                input = Check(CreateFile("CONIN$", Read | Write, 3, IntPtr.Zero, OpenExisting, 0, IntPtr.Zero));
                output = Check(CreateFile("CONOUT$", Read | Write, 3, IntPtr.Zero, OpenExisting, 0, IntPtr.Zero));
                if (!GetConsoleMode(input, out inputMode) || !GetConsoleMode(output, out outputMode))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
            } catch { Dispose(); throw; }
        }
        public bool Restore() {
            bool restoredInput = SetConsoleMode(input, inputMode);
            bool restoredOutput = SetConsoleMode(output, outputMode);
            return restoredInput && restoredOutput;
        }
        public void Dispose() {
            if (output != null) output.Dispose();
            if (input != null) input.Dispose();
        }
    }

    readonly List<SafeFileHandle> directories = new List<SafeFileHandle>();
    readonly string path;
    SafeFileHandle original, guard;
    FileStream verified;

    static SafeFileHandle Check(SafeFileHandle h) {
        if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        return h;
    }
    static Info Inspect(SafeFileHandle h, bool directory) {
        Info info;
        if (!GetFileInformationByHandle(h, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if ((info.Attributes & 0x400) != 0 || ((info.Attributes & 16) != 0) != directory ||
            (!directory && info.Links != 1)) throw new IOException("Linked presenter path refused.");
        return info;
    }
    static bool Trusted(SecurityIdentifier sid, SecurityIdentifier user) {
        return sid == user || sid.IsWellKnown(WellKnownSidType.LocalSystemSid) ||
            sid.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid) ||
            sid.Value == "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"; // TrustedInstaller
    }
    static void CheckAccess(SafeFileHandle handle, bool leaf) {
        uint needed;
        byte[] data = new byte[65536];
        if (!GetKernelObjectSecurity(handle, 5, data, (uint)data.Length, out needed))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        var descriptor = new RawSecurityDescriptor(data, 0);
        var user = WindowsIdentity.GetCurrent().User;
        if (descriptor.Owner == null || !Trusted(descriptor.Owner, user) || descriptor.DiscretionaryAcl == null)
            throw new IOException("Untrusted presenter owner or permissions.");
        // Delete, delete-child, change ACL/owner, write attributes or generic
        // write/all. Also refuse file/directory creation in the working root.
        int unsafeRights = 0x500d0150 | (leaf ? 6 : 0);
        foreach (GenericAce ace in descriptor.DiscretionaryAcl) {
            if ((ace.AceFlags & AceFlags.InheritOnly) != 0) continue;
            var rule = ace as QualifiedAce;
            if (rule == null || (rule.AceQualifier == AceQualifier.AccessAllowed &&
                (rule.AccessMask & unsafeRights) != 0 && !Trusted(rule.SecurityIdentifier, user)))
                throw new IOException("Writable presenter path refused.");
        }
    }

    public BoxFileLease(string filename) {
        path = filename;
        var root = Path.GetDirectoryName(path);
        var drive = new DriveInfo(Path.GetPathRoot(root));
        if (drive.DriveType != DriveType.Fixed || drive.DriveFormat != "NTFS" ||
            Path.GetFullPath(path) != path) throw new IOException("Local NTFS storage required.");
        var chain = new Stack<DirectoryInfo>();
        for (var d = new DirectoryInfo(root); d != null; d = d.Parent) chain.Push(d);
        try {
            while (chain.Count > 0) {
                var dir = chain.Pop();
                var h = Check(CreateFile(dir.FullName, Read, ShareRead, IntPtr.Zero,
                    OpenExisting, Directory | NoFollow, IntPtr.Zero));
                directories.Add(h);
                Inspect(h, true);
                CheckAccess(h, chain.Count == 0);
            }
            // The first reopen can fail. Keep disposition rights on the creator itself.
            var created = Check(CreateFile(path, Read | Delete, ShareRead, IntPtr.Zero, CreateNew, NoFollow, IntPtr.Zero));
            try {
                original = Check(ReOpenFile(created, Read, ShareAll, NoFollow));
            } catch {
                Remove(created);
                throw;
            } finally { created.Dispose(); }
            // A deny-delete guard cannot coexist with DELETE access. Recheck the
            // name after the transition, before handing out any writable handle.
            guard = Check(ReOpenFile(original, Read, 3, NoFollow));
            CheckName();
            CheckAccess(guard, true);
        } catch { Dispose(); throw; }
    }
    public FileStream Writer() {
        return new FileStream(Check(ReOpenFile(original, Write, ShareRead, NoFollow)), FileAccess.Write);
    }
    public FileStream LockReader() {
        verified = new FileStream(Check(ReOpenFile(original, Read, ShareRead, NoFollow)), FileAccess.Read);
        CheckName();
        return verified;
    }
    public void CheckName() {
        foreach (var dir in directories) Inspect(dir, true);
        var a = Inspect(original, false);
        using (var named = Check(CreateFile(path, Read, ShareRead, IntPtr.Zero, OpenExisting, NoFollow, IntPtr.Zero))) {
            var b = Inspect(named, false);
            if (a.Volume != b.Volume || a.IndexHigh != b.IndexHigh || a.IndexLow != b.IndexLow)
                throw new IOException("Presenter identity changed.");
        }
    }
    static void Remove(SafeFileHandle file) {
        int remove = 1;
        if (!SetFileInformationByHandle(file, 4, ref remove, 4))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    public void Dispose() {
        try {
            if (verified != null) verified.Dispose();
            if (guard != null) guard.Dispose();
            if (original != null && !original.IsClosed) {
                // Never remove a pathname after dropping the execution lock.
                using (var file = Check(ReOpenFile(original, Delete | 128, ShareAll, NoFollow))) {
                    var a = Inspect(original, false);
                    var b = Inspect(file, false);
                    if (a.Volume != b.Volume || a.IndexHigh != b.IndexHigh || a.IndexLow != b.IndexLow)
                        throw new IOException("Presenter cleanup identity changed.");
                    Remove(file);
                }
            }
        } finally {
            if (original != null) original.Dispose();
            for (int i = directories.Count - 1; i >= 0; i--) directories[i].Dispose();
        }
    }
}
'@
    $typeName = 'BoxFileLease' + [Guid]::NewGuid().ToString('N')
    $leaseType = Add-Type -TypeDefinition $source.Replace('BoxFileLease', $typeName) -PassThru |
        Where-Object { $_.Name -eq $typeName }

    $path = [IO.Path]::Combine($root, 'box-presenter-' + [Guid]::NewGuid().ToString('N') + '.exe')
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $request = [Net.HttpWebRequest]::Create("https://citadel.box/presenter/artifacts/$digest/box-installer")
    $request.AllowAutoRedirect = $false
    $request.Proxy = $null
    $request.UseDefaultCredentials = $false
    $request.Timeout = (Remaining)
    $request.ReadWriteTimeout = (Remaining)
    $response = $null
    $lease = $null
    try {
        $lease = $leaseType::new($path)
        [void](Remaining)
        $fetch = $request.GetResponseAsync()
        Wait-Operation $fetch
        $response = $fetch.Result
        if ([int]$response.StatusCode -ne 200) { throw 'Presenter download refused.' }
        $stream = $response.GetResponseStream()
        $file = $lease.Writer()
        try {
            $buffer = New-Object byte[] 65536
            while ($true) {
                [void](Remaining)
                $read = $stream.ReadAsync($buffer, 0, $buffer.Length)
                Wait-Operation $read
                $count = $read.Result
                if ($count -eq 0) { break }
                if ($file.Length + $count -gt $size) { throw 'Presenter too large.' }
                $file.Write($buffer, 0, $count)
            }
        } finally { $file.Dispose() }

        $verified = $lease.LockReader()
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $actual = [BitConverter]::ToString($sha.ComputeHash($verified)).Replace('-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
        if ($verified.Length -ne $size -or $actual -cne $digest) { throw 'Presenter verification failed.' }
        $lease.CheckName()
        $choice = Show-Chooser $path
        if ($choice -ceq 'cancel') { throw 'Box setup cancelled.' }
        throw "Box is unavailable. No $choice sign-in or install started."
    } finally {
        try {
            $request.Abort()
            if ($response) { $response.Close() }
        } finally {
            if ($lease) { $lease.Dispose() }
        }
    }
}
