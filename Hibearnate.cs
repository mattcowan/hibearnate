// Native helpers for Hibearnate.ps1. Compiled at launch with Add-Type, so this
// file stays within C# 5 (the compiler that ships with Windows PowerShell 5.1).

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Diagnostics.Eventing.Reader;
using System.Globalization;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace Hibearnate
{
    // Reads and writes power settings on the active scheme through the powrprof
    // API. Unlike `powercfg /query`, this sees settings Windows marks hidden (the
    // lid close action is hidden on this machine) and never parses localized text.
    public static class PowerSettings
    {
        [DllImport("powrprof.dll")]
        private static extern uint PowerGetActiveScheme(IntPtr userRootPowerKey, out IntPtr activePolicyGuid);
        [DllImport("powrprof.dll")]
        private static extern uint PowerSetActiveScheme(IntPtr userRootPowerKey, ref Guid schemeGuid);
        [DllImport("powrprof.dll")]
        private static extern uint PowerReadACValueIndex(IntPtr rootPowerKey, ref Guid schemeGuid, ref Guid subGroup, ref Guid setting, out uint value);
        [DllImport("powrprof.dll")]
        private static extern uint PowerReadDCValueIndex(IntPtr rootPowerKey, ref Guid schemeGuid, ref Guid subGroup, ref Guid setting, out uint value);
        [DllImport("powrprof.dll")]
        private static extern uint PowerWriteACValueIndex(IntPtr rootPowerKey, ref Guid schemeGuid, ref Guid subGroup, ref Guid setting, uint value);
        [DllImport("powrprof.dll")]
        private static extern uint PowerWriteDCValueIndex(IntPtr rootPowerKey, ref Guid schemeGuid, ref Guid subGroup, ref Guid setting, uint value);
        // Returns BOOLEAN (1 byte), not BOOL (4 bytes); without I1 the upper bytes
        // of the register are read too and a failure can look like success.
        [DllImport("powrprof.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.I1)]
        private static extern bool SetSuspendState(
            [MarshalAs(UnmanagedType.I1)] bool hibernate,
            [MarshalAs(UnmanagedType.I1)] bool forceCritical,
            [MarshalAs(UnmanagedType.I1)] bool disableWakeEvent);
        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr mem);
        [DllImport("kernel32.dll")]
        private static extern uint SetThreadExecutionState(uint flags);

        private const uint ES_CONTINUOUS = 0x80000000;
        private const uint ES_SYSTEM_REQUIRED = 0x00000001;
        private const uint ES_DISPLAY_REQUIRED = 0x00000002;

        // Each SetThreadExecutionState call replaces the thread's flags, so
        // Keep Working and Keep screen on share one call through ApplyRequests.
        // Without that, leaving Keep Working would also end Keep screen on.
        private static bool systemRequired;
        private static bool displayRequired;

        private static void Check(uint result, string call)
        {
            if (result != 0)
            {
                throw new Win32Exception((int)result, call + " failed with error " + result);
            }
        }

        // The power plan that Read, Write and Commit act on.
        public static Guid ActiveScheme()
        {
            return GetActiveScheme();
        }

        private static Guid GetActiveScheme()
        {
            IntPtr ptr;
            Check(PowerGetActiveScheme(IntPtr.Zero, out ptr), "PowerGetActiveScheme");
            try
            {
                return (Guid)Marshal.PtrToStructure(ptr, typeof(Guid));
            }
            finally
            {
                LocalFree(ptr);
            }
        }

        // Returns { AC value, DC value } for one setting on the active scheme.
        public static uint[] Read(Guid subGroup, Guid setting)
        {
            Guid scheme = GetActiveScheme();
            uint ac, dc;
            Check(PowerReadACValueIndex(IntPtr.Zero, ref scheme, ref subGroup, ref setting, out ac), "PowerReadACValueIndex");
            Check(PowerReadDCValueIndex(IntPtr.Zero, ref scheme, ref subGroup, ref setting, out dc), "PowerReadDCValueIndex");
            return new uint[] { ac, dc };
        }

        // Writes AC and DC together so they never drift apart. Call Commit()
        // afterwards; Windows only applies scheme edits on re-activation.
        public static void Write(Guid subGroup, Guid setting, uint ac, uint dc)
        {
            Guid scheme = GetActiveScheme();
            Check(PowerWriteACValueIndex(IntPtr.Zero, ref scheme, ref subGroup, ref setting, ac), "PowerWriteACValueIndex");
            Check(PowerWriteDCValueIndex(IntPtr.Zero, ref scheme, ref subGroup, ref setting, dc), "PowerWriteDCValueIndex");
        }

        public static void Commit()
        {
            Guid scheme = GetActiveScheme();
            Check(PowerSetActiveScheme(IntPtr.Zero, ref scheme), "PowerSetActiveScheme");
        }

        public static void Hibernate()
        {
            if (!SetSuspendState(true, false, false))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
        }

        // Holds a "system required" request on the calling thread, which blocks
        // idle sleep for as long as this process lives. Windows drops the request
        // automatically if the process dies, so a crash cannot leave it stuck on.
        public static void KeepSystemAwake(bool on)
        {
            systemRequired = on;
            ApplyRequests();
        }

        // Holds a "display required" request (plus "system required", since a
        // screen that stays on is pointless on a sleeping machine). It resets
        // the display idle timer, so the display does not turn off, and the
        // session does not lock when sign-in is required at display off. It
        // writes no power setting, and Windows drops it when the process dies.
        // It does not stop a screen saver.
        public static void KeepDisplayOn(bool on)
        {
            displayRequired = on;
            ApplyRequests();
        }

        // Must run on the thread that made the earlier calls (the tray's UI
        // thread): the request belongs to the calling thread.
        private static void ApplyRequests()
        {
            uint flags = ES_CONTINUOUS;
            if (systemRequired || displayRequired) { flags |= ES_SYSTEM_REQUIRED; }
            if (displayRequired) { flags |= ES_DISPLAY_REQUIRED; }
            SetThreadExecutionState(flags);
        }
    }

    public static class UserIdle
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct LASTINPUTINFO
        {
            public uint cbSize;
            public uint dwTime;
        }

        [DllImport("user32.dll")]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO info);

        // Time since the last keyboard or mouse input in this session.
        public static TimeSpan Get()
        {
            LASTINPUTINFO info = new LASTINPUTINFO();
            info.cbSize = (uint)Marshal.SizeOf(info);
            if (!GetLastInputInfo(ref info))
            {
                return TimeSpan.Zero;
            }
            uint now = unchecked((uint)Environment.TickCount);
            return TimeSpan.FromMilliseconds(unchecked(now - info.dwTime));
        }
    }

    public class StuckKeyResult
    {
        public string[] Released;
        public string[] StillDown;
    }

    // Sends a key-up for each key that Windows reports as down. It reads the key
    // state only when the user asks, so it never records typing. The scan starts
    // above the mouse buttons (0x01, 0x02, 0x04, 0x05, 0x06), and it only ever
    // sends key-ups. A key-up does not change a lock key's toggle state: Windows
    // flips that on key-down.
    public static class StuckKeys
    {
        [DllImport("user32.dll")]
        private static extern short GetAsyncKeyState(int vk);
        [DllImport("user32.dll")]
        private static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extraInfo);
        [DllImport("user32.dll")]
        private static extern uint MapVirtualKey(uint code, uint mapType);

        private const int FirstVk = 0x08;
        private const int LastVk = 0xFE;
        private const int KeyDownBit = 0x8000;
        private const uint KEYEVENTF_EXTENDEDKEY = 0x1;
        private const uint KEYEVENTF_KEYUP = 0x2;
        private const uint MAPVK_VK_TO_VSC = 0;
        private const int VkShift = 0x10;
        private const int VkControl = 0x11;
        private const int VkAlt = 0x12;

        // Injected input reaches the key state through the input thread and any
        // low-level hooks that other apps install, so it is not instant. The wait
        // ends as soon as the keys read as up. Only a key that stays down costs
        // the full time. This runs on the UI thread, so keep it short.
        private const int WaitMs = 200;

        public static StuckKeyResult Release()
        {
            List<int> down = ReadDown();
            if (down.Count > 0)
            {
                // The generic keys read as down while a side-specific key is
                // down, so send them only if they stay down without it.
                List<int> specific = down.FindAll(delegate(int vk) { return !IsGeneric(vk); });
                foreach (int vk in specific)
                {
                    SendKeyUp(vk);
                }
                WaitUntilUp(specific);

                List<int> generic = down.FindAll(IsGeneric);
                foreach (int vk in generic)
                {
                    if (IsDown(vk))
                    {
                        SendKeyUp(vk);
                    }
                }
                WaitUntilUp(generic);
            }

            List<int> released = new List<int>();
            List<int> stillDown = new List<int>();
            foreach (int vk in down)
            {
                (IsDown(vk) ? stillDown : released).Add(vk);
            }
            StuckKeyResult result = new StuckKeyResult();
            result.Released = Names(released);
            result.StillDown = Names(stillDown);
            return result;
        }

        private static List<int> ReadDown()
        {
            List<int> down = new List<int>();
            for (int vk = FirstVk; vk <= LastVk; vk++)
            {
                if (IsDown(vk))
                {
                    down.Add(vk);
                }
            }
            return down;
        }

        private static bool IsDown(int vk)
        {
            return (GetAsyncKeyState(vk) & KeyDownBit) != 0;
        }

        private static bool IsGeneric(int vk)
        {
            return vk == VkShift || vk == VkControl || vk == VkAlt;
        }

        private static void WaitUntilUp(List<int> keys)
        {
            Stopwatch clock = Stopwatch.StartNew();
            while (keys.Exists(IsDown) && clock.ElapsedMilliseconds < WaitMs)
            {
                Thread.Sleep(5);
            }
        }

        private static void SendKeyUp(int vk)
        {
            uint flags = KEYEVENTF_KEYUP | (IsExtended(vk) ? KEYEVENTF_EXTENDEDKEY : 0);
            byte scan = (byte)MapVirtualKey((uint)vk, MAPVK_VK_TO_VSC);
            keybd_event((byte)vk, scan, flags, UIntPtr.Zero);
        }

        // The keys that the keyboard sends with an E0 prefix.
        private static bool IsExtended(int vk)
        {
            return (vk >= 0x21 && vk <= 0x28)    // Page Up to Down arrow
                || vk == 0x2C || vk == 0x2D || vk == 0x2E    // Print Screen, Insert, Delete
                || (vk >= 0x5B && vk <= 0x5D)    // Windows keys, Menu key
                || vk == 0x6F || vk == 0x90      // numeric keypad /, Num Lock
                || vk == 0xA3 || vk == 0xA5      // Right Ctrl, Right Alt
                || (vk >= 0xA6 && vk <= 0xB7);   // browser, volume and media keys
        }

        // Leaves out Alt when Left Alt or Right Alt is in the list (and the same
        // for Shift and Ctrl): the generic key is the same key, named twice.
        private static string[] Names(List<int> keys)
        {
            List<string> names = new List<string>();
            foreach (int vk in keys)
            {
                bool namedBySide =
                    (vk == VkShift && (keys.Contains(0xA0) || keys.Contains(0xA1))) ||
                    (vk == VkControl && (keys.Contains(0xA2) || keys.Contains(0xA3))) ||
                    (vk == VkAlt && (keys.Contains(0xA4) || keys.Contains(0xA5)));
                if (!namedBySide)
                {
                    names.Add(KeyName(vk));
                }
            }
            return names.ToArray();
        }

        private static string KeyName(int vk)
        {
            switch (vk)
            {
                case 0x0D: return "Enter";
                case 0x10: return "Shift";
                case 0x11: return "Ctrl";
                case 0x12: return "Alt";
                case 0x14: return "Caps Lock";
                case 0x1B: return "Esc";
                case 0x21: return "Page Up";
                case 0x22: return "Page Down";
                case 0x2C: return "Print Screen";
                case 0x5B: return "Left Windows";
                case 0x5C: return "Right Windows";
                case 0x5D: return "Menu";
                case 0x90: return "Num Lock";
                case 0x91: return "Scroll Lock";
                case 0xA0: return "Left Shift";
                case 0xA1: return "Right Shift";
                case 0xA2: return "Left Ctrl";
                case 0xA3: return "Right Ctrl";
                case 0xA4: return "Left Alt";
                case 0xA5: return "Right Alt";
            }
            if (vk >= 0x30 && vk <= 0x39)
            {
                return ((char)vk).ToString();    // the Keys names are D0 to D9
            }
            return Enum.IsDefined(typeof(Keys), vk) ? ((Keys)vk).ToString() : "Key 0x" + vk.ToString("X2");
        }
    }

    public class HotkeyEventArgs : EventArgs
    {
        public int Id { get; private set; }

        public HotkeyEventArgs(int id)
        {
            Id = id;
        }
    }

    // Invisible window that receives the global hotkeys and the lid and display
    // power notifications. Its WndProc runs on the thread that created it, so
    // PowerShell event handlers attached here run on the tray's UI thread.
    public class MessageWindow : NativeWindow, IDisposable
    {
        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint modifiers, uint vk);
        [DllImport("user32.dll")]
        private static extern bool UnregisterHotKey(IntPtr hWnd, int id);
        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr RegisterPowerSettingNotification(IntPtr recipient, ref Guid setting, uint flags);
        [DllImport("user32.dll")]
        private static extern bool UnregisterPowerSettingNotification(IntPtr handle);

        public const uint MOD_ALT = 0x1;
        public const uint MOD_CONTROL = 0x2;
        public const uint MOD_SHIFT = 0x4;
        public const uint MOD_WIN = 0x8;
        private const uint MOD_NOREPEAT = 0x4000;
        private const int WM_HOTKEY = 0x0312;
        private const int WM_ENDSESSION = 0x0016;
        private const int WM_POWERBROADCAST = 0x0218;
        private const int PBT_POWERSETTINGCHANGE = 0x8013;

        private static readonly Guid GUID_LIDSWITCH_STATE_CHANGE = new Guid("BA3E0F4D-B817-4094-A2D1-D56379E6A0F3");
        private static readonly Guid GUID_CONSOLE_DISPLAY_STATE = new Guid("6FE69556-704A-47A0-8F24-C28D936FDA47");

        private IntPtr lidNotify = IntPtr.Zero;
        private IntPtr displayNotify = IntPtr.Zero;
        private readonly HashSet<int> hotkeyIds = new HashSet<int>();

        // The Id in the event arguments is the one given to RegisterHotkey.
        public event EventHandler<HotkeyEventArgs> HotkeyPressed;
        public event EventHandler LidChanged;
        public event EventHandler DisplayChanged;

        // Sign-out, restart or shutdown is in progress (WM_ENDSESSION with
        // wParam TRUE). Handlers must finish fast; Windows does not wait long.
        public event EventHandler SessionEnding;

        // Null until Windows sends the first lid notification (it sends one
        // right after registration on hardware that has a lid).
        public bool? LidOpen { get; private set; }

        // 0 = off, 1 = on, 2 = dimmed, -1 = not reported yet.
        public int DisplayState { get; private set; }

        public MessageWindow()
        {
            DisplayState = -1;
            CreateHandle(new CreateParams());
        }

        // Returns false when another app (or another id here) already owns the
        // key combination. Ids must be between 0 and 0xBFFF.
        public bool RegisterHotkey(int id, uint modifiers, Keys key)
        {
            if (hotkeyIds.Contains(id))
            {
                UnregisterHotkey(id);
            }
            if (!RegisterHotKey(Handle, id, modifiers | MOD_NOREPEAT, (uint)key))
            {
                return false;
            }
            hotkeyIds.Add(id);
            return true;
        }

        public void UnregisterHotkey(int id)
        {
            if (hotkeyIds.Remove(id))
            {
                UnregisterHotKey(Handle, id);
            }
        }

        public void RegisterPowerNotifications()
        {
            Guid lid = GUID_LIDSWITCH_STATE_CHANGE;
            Guid display = GUID_CONSOLE_DISPLAY_STATE;
            lidNotify = RegisterPowerSettingNotification(Handle, ref lid, 0);
            displayNotify = RegisterPowerSettingNotification(Handle, ref display, 0);
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WM_HOTKEY)
            {
                EventHandler<HotkeyEventArgs> handler = HotkeyPressed;
                if (handler != null)
                {
                    handler(this, new HotkeyEventArgs(m.WParam.ToInt32()));
                }
            }
            else if (m.Msg == WM_ENDSESSION && m.WParam != IntPtr.Zero)
            {
                Raise(SessionEnding);
            }
            else if (m.Msg == WM_POWERBROADCAST && m.WParam.ToInt32() == PBT_POWERSETTINGCHANGE)
            {
                // POWERBROADCAST_SETTING: GUID (16 bytes), DWORD DataLength, then the data.
                Guid setting = (Guid)Marshal.PtrToStructure(m.LParam, typeof(Guid));
                int data = Marshal.ReadInt32(m.LParam, 20);
                if (setting == GUID_LIDSWITCH_STATE_CHANGE)
                {
                    LidOpen = data != 0;
                    Raise(LidChanged);
                }
                else if (setting == GUID_CONSOLE_DISPLAY_STATE)
                {
                    DisplayState = data;
                    Raise(DisplayChanged);
                }
                m.Result = new IntPtr(1);
                return;
            }
            base.WndProc(ref m);
        }

        private void Raise(EventHandler handler)
        {
            if (handler != null)
            {
                handler(this, EventArgs.Empty);
            }
        }

        public void Dispose()
        {
            foreach (int id in hotkeyIds)
            {
                UnregisterHotKey(Handle, id);
            }
            hotkeyIds.Clear();
            if (lidNotify != IntPtr.Zero)
            {
                UnregisterPowerSettingNotification(lidNotify);
                lidNotify = IntPtr.Zero;
            }
            if (displayNotify != IntPtr.Zero)
            {
                UnregisterPowerSettingNotification(displayNotify);
                displayNotify = IntPtr.Zero;
            }
            DestroyHandle();
        }
    }

    // One HTTP request to the dashboard, with a limit on the whole exchange.
    //
    // The tray calls this on its UI thread when the menu opens, so the limit
    // must hold whatever answers on the port. Invoke-RestMethod -TimeoutSec
    // did not give that: it sets HttpWebRequest.Timeout, which only covers
    // the wait for the response headers. The body is read under
    // ReadWriteTimeout (5 minutes by default, and per read, so a server that
    // sends one byte now and then is never cut off). A program on the port
    // that sent the headers and then stalled held the UI thread, and with it
    // the poll, the exit event and WM_ENDSESSION.
    //
    // The request runs on a thread pool thread and the caller waits for it
    // for totalMs at most, then aborts it. The wait is on the task, not on
    // the socket, so no socket option can extend it. No PowerShell runs on
    // the pool thread, only this code.
    //
    // Also on purpose: no proxy (the address is loopback, and the system
    // proxy settings must not matter), no redirect (the dashboard sends none,
    // so a redirect means something else is on the port), only status 200,
    // and a size limit on the answer.
    public static class DashboardHttp
    {
        public static string Get(string url, int totalMs, int maxBytes)
        {
            return Run(url, null, totalMs, maxBytes);
        }

        // Sends body as JSON (UTF-8).
        public static string Post(string url, string body, int totalMs, int maxBytes)
        {
            return Run(url, body ?? "", totalMs, maxBytes);
        }

        private static string Run(string url, string body, int totalMs, int maxBytes)
        {
            HttpWebRequest request = (HttpWebRequest)WebRequest.Create(url);
            request.Method = body == null ? "GET" : "POST";
            request.Proxy = null;
            request.AllowAutoRedirect = false;
            request.KeepAlive = false;
            request.Accept = "application/json";
            // Second line of defense: if the abort below ever fails to end a
            // blocked call, the pool thread is still released after this long.
            // One second more than the caller's wait, so the wait always ends
            // first and the error is always "no complete answer within ...".
            // Set equal, the two raced, and the log said either that or "The
            // operation has timed out." (seen on .NET Framework 4.8).
            request.Timeout = totalMs + 1000;
            request.ReadWriteTimeout = totalMs + 1000;
            // Without this, a POST waits up to 350 ms for "100 Continue"
            // from a server that does not send it.
            request.ServicePoint.Expect100Continue = false;

            // Typed delegates, so the old compiler has one overload to pick.
            Func<string> send = delegate { return Send(request, body, maxBytes); };
            Task<string> task = Task.Run<string>(send);
            bool finished;
            try
            {
                finished = task.Wait(totalMs);
            }
            catch (AggregateException e)
            {
                throw new WebException(e.GetBaseException().Message, e.GetBaseException());
            }
            if (!finished)
            {
                request.Abort();
                // The abort makes the task fail later. Read that exception, so
                // it never counts as unobserved.
                Action<Task<string>> observe = delegate(Task<string> t) { GC.KeepAlive(t.Exception); };
                task.ContinueWith(observe, TaskContinuationOptions.OnlyOnFaulted);
                throw new TimeoutException("no complete answer within " + totalMs + " ms");
            }
            return task.Result;
        }

        private static string Send(HttpWebRequest request, string body, int maxBytes)
        {
            if (body != null)
            {
                byte[] bytes = Encoding.UTF8.GetBytes(body);
                request.ContentType = "application/json";
                request.ContentLength = bytes.Length;
                using (Stream stream = request.GetRequestStream())
                {
                    stream.Write(bytes, 0, bytes.Length);
                }
            }
            // GetResponse throws for 4xx and 5xx. With no automatic redirect,
            // a 3xx arrives here as a normal response.
            using (HttpWebResponse response = (HttpWebResponse)request.GetResponse())
            {
                if (response.StatusCode != HttpStatusCode.OK)
                {
                    throw new WebException("the answer was HTTP status " + (int)response.StatusCode + ", not 200");
                }
                using (Stream stream = response.GetResponseStream())
                using (MemoryStream buffer = new MemoryStream())
                {
                    byte[] chunk = new byte[8192];
                    int read;
                    while ((read = stream.Read(chunk, 0, chunk.Length)) > 0)
                    {
                        if (buffer.Length + read > maxBytes)
                        {
                            // Do not read the rest: closing an unread response
                            // can drain it first.
                            request.Abort();
                            throw new InvalidDataException("the answer is larger than " + maxBytes + " bytes");
                        }
                        buffer.Write(chunk, 0, read);
                    }
                    // GetString keeps a UTF-8 BOM as U+FEFF, and ConvertFrom-Json
                    // fails on it ("Invalid JSON primitive"). Invoke-RestMethod
                    // dropped it, so drop it here too.
                    return Encoding.UTF8.GetString(buffer.ToArray()).TrimStart((char)0xFEFF);
                }
            }
        }
    }

    // Reads Kernel-Power events from the System log, for the thermal hibernate
    // report. The System log is readable without admin rights.
    //
    // Same shape as DashboardHttp: the read runs on a thread pool thread and
    // the caller (the tray's UI thread) waits for it for totalMs at most, then
    // cancels it. A normal read takes under 100 ms, but the event log service
    // can be slow right after a boot, and the UI thread must not wait on it.
    public static class KernelPowerLog
    {
        // Returns the events' XML (EventLogRecord.ToXml), oldest first: at
        // most maxEvents, the newest ones. The caller parses the XML, so a
        // saved export (wevtutil /f:xml) goes through the same code in tests.
        public static string[] Read(int[] ids, DateTime sinceUtc, int totalMs, int maxEvents)
        {
            if (ids == null || ids.Length == 0)
            {
                throw new ArgumentException("no event ids");
            }
            StringBuilder idTest = new StringBuilder();
            foreach (int id in ids)
            {
                if (idTest.Length > 0)
                {
                    idTest.Append(" or ");
                }
                idTest.Append("EventID=").Append(id.ToString(CultureInfo.InvariantCulture));
            }
            string since = sinceUtc.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ", CultureInfo.InvariantCulture);
            string xpath = "*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and (" + idTest +
                ") and TimeCreated[@SystemTime>='" + since + "']]]";
            EventLogQuery query =
                new EventLogQuery("System", PathType.LogName, xpath);
            // Newest first, so the cap drops the oldest events.
            query.ReverseDirection = true;

            // The reader is created on the pool thread (opening the query can
            // block too); the state lets the caller cancel it.
            ReadState state = new ReadState();
            Func<string[]> read = delegate { return ReadAll(query, state, maxEvents); };
            Task<string[]> task = Task.Run<string[]>(read);
            bool finished;
            try
            {
                finished = task.Wait(totalMs);
            }
            catch (AggregateException e)
            {
                throw new InvalidOperationException(e.GetBaseException().Message, e.GetBaseException());
            }
            if (!finished)
            {
                EventLogReader reader;
                lock (state)
                {
                    state.Canceled = true;
                    reader = state.Reader;
                }
                // A timeout while the pool thread is still in the
                // EventLogReader constructor leaves no reader to cancel:
                // Canceled makes that thread close the reader without reading
                // (ReadEvent() has no time limit of its own), so a retry never
                // runs beside an old read.
                if (reader != null)
                {
                    try
                    {
                        reader.CancelReading();
                    }
                    catch (Exception)
                    {
                        // The task ends by itself later; the caller has moved on.
                    }
                }
                Action<Task<string[]>> observe = delegate(Task<string[]> t) { GC.KeepAlive(t.Exception); };
                task.ContinueWith(observe, TaskContinuationOptions.OnlyOnFaulted);
                throw new TimeoutException("no answer from the System log within " + totalMs + " ms");
            }
            return task.Result;
        }

        // The same read with no wait at all: it returns at once, and the caller
        // looks at IsCompleted on a later poll. For a read whose answer is not
        // needed now (the sleep report), so the UI thread pays nothing for it.
        // The time limit still applies, so a stuck read ends by itself.
        public static Task<string[]> ReadLater(int[] ids, DateTime sinceUtc, int totalMs, int maxEvents)
        {
            Func<string[]> read = delegate { return Read(ids, sinceUtc, totalMs, maxEvents); };
            return Task.Run<string[]>(read);
        }

        // Shared by the caller and the pool thread; both lock it.
        private sealed class ReadState
        {
            public EventLogReader Reader;
            public bool Canceled;
        }

        private static string[] ReadAll(EventLogQuery query,
            ReadState state, int maxEvents)
        {
            List<string> found = new List<string>();
            using (EventLogReader reader = new EventLogReader(query))
            {
                lock (state)
                {
                    if (state.Canceled)
                    {
                        // The caller timed out while the reader opened.
                        return new string[0];
                    }
                    state.Reader = reader;
                }
                while (found.Count < maxEvents)
                {
                    lock (state)
                    {
                        if (state.Canceled)
                        {
                            break;
                        }
                    }
                    using (EventRecord record = reader.ReadEvent())
                    {
                        if (record == null)
                        {
                            break;
                        }
                        found.Add(record.ToXml());
                    }
                }
            }
            found.Reverse();
            return found.ToArray();
        }
    }

    // How full the memory is. Numbers only: no process is opened here.
    public class MemoryInfo
    {
        public int UsedPercent;    // physical memory in use
        public int CommitPercent;  // committed memory of the commit limit (RAM + page file)
        public long TotalMb;
        public long FreeMb;
    }

    public static class SystemHealth
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct MEMORYSTATUSEX
        {
            public uint dwLength;
            public uint dwMemoryLoad;
            public ulong ullTotalPhys;
            public ulong ullAvailPhys;
            public ulong ullTotalPageFile;
            public ulong ullAvailPageFile;
            public ulong ullTotalVirtual;
            public ulong ullAvailVirtual;
            public ulong ullAvailExtendedVirtual;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX status);

        public static MemoryInfo Memory()
        {
            MEMORYSTATUSEX m = new MEMORYSTATUSEX();
            m.dwLength = (uint)Marshal.SizeOf(m);
            if (!GlobalMemoryStatusEx(ref m))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            MemoryInfo info = new MemoryInfo();
            info.UsedPercent = (int)m.dwMemoryLoad;
            // Windows calls it "page file", but the number is the commit limit.
            info.CommitPercent = m.ullTotalPageFile == 0 ? 0
                : (int)(100 * (m.ullTotalPageFile - m.ullAvailPageFile) / m.ullTotalPageFile);
            info.TotalMb = (long)(m.ullTotalPhys / 1048576);
            info.FreeMb = (long)(m.ullAvailPhys / 1048576);
            return info;
        }

        // The programs that hold the most private memory, all processes with
        // one name counted together ("node 14x 6.1 GB"): a memory warning is
        // only useful if it says what to close. Called once per warning, not on
        // every poll.
        public static string TopMemory(int count)
        {
            Dictionary<string, long> bytes = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
            Dictionary<string, int> copies = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            foreach (Process p in Process.GetProcesses())
            {
                using (p)
                {
                    try
                    {
                        string name = p.ProcessName;
                        long size = p.PrivateMemorySize64;
                        long sum;
                        int n;
                        bytes.TryGetValue(name, out sum);
                        copies.TryGetValue(name, out n);
                        bytes[name] = sum + size;
                        copies[name] = n + 1;
                    }
                    catch (Exception)
                    {
                        // It ended between the list and the read.
                    }
                }
            }
            List<KeyValuePair<string, long>> list = new List<KeyValuePair<string, long>>(bytes);
            list.Sort(delegate(KeyValuePair<string, long> a, KeyValuePair<string, long> b) { return b.Value.CompareTo(a.Value); });
            StringBuilder text = new StringBuilder();
            for (int i = 0; i < list.Count && i < count; i++)
            {
                if (text.Length > 0)
                {
                    text.Append(", ");
                }
                int n = copies[list[i].Key];
                text.Append(list[i].Key);
                if (n > 1)
                {
                    text.Append(' ').Append(n.ToString(CultureInfo.InvariantCulture)).Append('x');
                }
                text.Append(' ').Append((list[i].Value / 1073741824.0).ToString("0.0", CultureInfo.InvariantCulture)).Append(" GB");
            }
            return text.ToString();
        }
    }

    public class ClaudeSample
    {
        public int Sessions;
        public int BusySessions;
        public double MaxCpuMs;
        public int Spawns;
        public string Detail;
    }

    // Measures what each Claude Code session did between two calls. A session is
    // one Claude process that is not itself a child of another Claude process,
    // plus every process below it (tool commands, test runs, MCP servers).
    //
    // A Claude process is either claude.exe (the native binary that the VS Code
    // extension and the native installer use) or node.exe running the npm
    // package's cli.js (what the `claude` command from `npm i -g` starts).
    //
    // A session counts as busy when either:
    //  - a process appeared in its tree since the last call. Idle sessions spawn
    //    nothing (measured: 18 idle sessions, 0 spawns in 90 s), while a session
    //    running tools spawns bash, git and the like constantly; or
    //  - its tree used at least busyThresholdMs of CPU, which catches one long
    //    build or test run that started before the last call.
    // claude.exe itself uses about as little CPU while the model generates as it
    // does idle, so neither signal sees pure model time. Pair this with another
    // signal (a busy lease, such as the one the dashboard writes) for that.
    public class ClaudeActivity
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct PROCESSENTRY32W
        {
            public uint dwSize;
            public uint cntUsage;
            public uint th32ProcessID;
            public IntPtr th32DefaultHeapID;
            public uint th32ModuleID;
            public uint cntThreads;
            public uint th32ParentProcessID;
            public int pcPriClassBase;
            public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string szExeFile;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint processId);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "Process32FirstW")]
        private static extern bool Process32First(IntPtr snapshot, ref PROCESSENTRY32W entry);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "Process32NextW")]
        private static extern bool Process32Next(IntPtr snapshot, ref PROCESSENTRY32W entry);
        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint access, bool inheritHandle, int processId);
        [DllImport("ntdll.dll")]
        private static extern int NtQueryInformationProcess(IntPtr process, int infoClass, IntPtr buffer, int length, out int returnLength);

        private const uint TH32CS_SNAPPROCESS = 0x2;
        private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
        private const int ProcessCommandLineInformation = 60;  // Windows 8.1 and later
        private const string NodeExe = "node.exe";
        private const string NodeMarker = "claude-code/cli";   // matched after \ -> /

        private readonly string exeName;
        private Dictionary<int, double> lastCpu = new Dictionary<int, double>();
        private HashSet<int> lastSeen = new HashSet<int>();
        // node.exe PID -> runs Claude Code. Reading a command line costs a
        // handle and two syscalls, so each node.exe is checked once while it lives.
        private Dictionary<int, bool> nodeIsClaude = new Dictionary<int, bool>();
        private bool primed;

        public ClaudeActivity(string exeName)
        {
            this.exeName = exeName;
        }

        // The first call only records a baseline and reports zero CPU.
        public ClaudeSample Sample(double busyThresholdMs)
        {
            Dictionary<int, int> parentOf = new Dictionary<int, int>();
            Dictionary<int, string> nameOf = new Dictionary<int, string>();
            Snapshot(parentOf, nameOf);
            ClassifyNodeProcesses(nameOf);

            Dictionary<int, List<int>> children = new Dictionary<int, List<int>>();
            foreach (KeyValuePair<int, int> pair in parentOf)
            {
                List<int> list;
                if (!children.TryGetValue(pair.Value, out list))
                {
                    list = new List<int>();
                    children[pair.Value] = list;
                }
                list.Add(pair.Key);
            }

            ClaudeSample result = new ClaudeSample();
            Dictionary<int, double> nowCpu = new Dictionary<int, double>();
            HashSet<int> nowSeen = new HashSet<int>();
            List<string> detail = new List<string>();

            foreach (KeyValuePair<int, string> pair in nameOf)
            {
                if (!IsClaude(pair.Key, nameOf))
                {
                    continue;
                }
                int parent;
                if (parentOf.TryGetValue(pair.Key, out parent) && IsClaude(parent, nameOf))
                {
                    continue; // counted as part of its parent session
                }

                // Parent IDs can point at a reused PID, so guard against cycles.
                double sessionDelta = 0;
                int sessionSpawns = 0;
                HashSet<int> seen = new HashSet<int>();
                Queue<int> queue = new Queue<int>();
                queue.Enqueue(pair.Key);
                while (queue.Count > 0)
                {
                    int pid = queue.Dequeue();
                    if (!seen.Add(pid))
                    {
                        continue;
                    }
                    nowSeen.Add(pid);
                    if (primed && !lastSeen.Contains(pid))
                    {
                        sessionSpawns++;
                    }
                    double cpu = CpuMs(pid);
                    if (cpu >= 0)
                    {
                        nowCpu[pid] = cpu;
                        double previous;
                        if (lastCpu.TryGetValue(pid, out previous))
                        {
                            sessionDelta += Math.Max(0, cpu - previous);
                        }
                        else if (primed)
                        {
                            sessionDelta += cpu; // started since the last sample
                        }
                    }
                    List<int> kids;
                    if (children.TryGetValue(pid, out kids))
                    {
                        foreach (int kid in kids)
                        {
                            queue.Enqueue(kid);
                        }
                    }
                }

                result.Sessions++;
                result.Spawns += sessionSpawns;
                if (sessionSpawns > 0 || sessionDelta >= busyThresholdMs)
                {
                    result.BusySessions++;
                }
                result.MaxCpuMs = Math.Max(result.MaxCpuMs, sessionDelta);
                detail.Add(pair.Key + ":" + Math.Round(sessionDelta) + "ms+" + sessionSpawns);
            }

            lastCpu = nowCpu;
            lastSeen = nowSeen;
            primed = true;
            result.Detail = string.Join(" ", detail.ToArray());
            return result;
        }

        private bool IsClaude(int pid, Dictionary<int, string> nameOf)
        {
            string name;
            if (!nameOf.TryGetValue(pid, out name))
            {
                return false;
            }
            if (string.Equals(name, exeName, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            bool isClaude;
            return nodeIsClaude.TryGetValue(pid, out isClaude) && isClaude;
        }

        // Checks each node.exe not seen before, and forgets PIDs that exited so
        // a reused PID is checked again.
        private void ClassifyNodeProcesses(Dictionary<int, string> nameOf)
        {
            List<int> gone = new List<int>();
            foreach (int pid in nodeIsClaude.Keys)
            {
                string name;
                if (!nameOf.TryGetValue(pid, out name) || !string.Equals(name, NodeExe, StringComparison.OrdinalIgnoreCase))
                {
                    gone.Add(pid);
                }
            }
            foreach (int pid in gone)
            {
                nodeIsClaude.Remove(pid);
            }

            foreach (KeyValuePair<int, string> pair in nameOf)
            {
                if (string.Equals(pair.Value, NodeExe, StringComparison.OrdinalIgnoreCase) && !nodeIsClaude.ContainsKey(pair.Key))
                {
                    string commandLine = CommandLine(pair.Key);
                    nodeIsClaude[pair.Key] = commandLine != null &&
                        commandLine.Replace('\\', '/').IndexOf(NodeMarker, StringComparison.OrdinalIgnoreCase) >= 0;
                }
            }
        }

        // Returns null if the process exited or denies access.
        private static string CommandLine(int pid)
        {
            IntPtr process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (process == IntPtr.Zero)
            {
                return null;
            }
            try
            {
                int length;
                NtQueryInformationProcess(process, ProcessCommandLineInformation, IntPtr.Zero, 0, out length);
                if (length <= 0)
                {
                    return null;
                }
                IntPtr buffer = Marshal.AllocHGlobal(length);
                try
                {
                    if (NtQueryInformationProcess(process, ProcessCommandLineInformation, buffer, length, out length) != 0)
                    {
                        return null;
                    }
                    // UNICODE_STRING: USHORT Length (bytes), USHORT MaximumLength, then a
                    // pointer aligned to pointer size; the text follows in the same buffer.
                    int bytes = Marshal.ReadInt16(buffer) & 0xFFFF;
                    IntPtr text = Marshal.ReadIntPtr(buffer, IntPtr.Size);
                    return text == IntPtr.Zero ? null : Marshal.PtrToStringUni(text, bytes / 2);
                }
                finally
                {
                    Marshal.FreeHGlobal(buffer);
                }
            }
            finally
            {
                CloseHandle(process);
            }
        }

        private static double CpuMs(int pid)
        {
            try
            {
                using (Process p = Process.GetProcessById(pid))
                {
                    return p.TotalProcessorTime.TotalMilliseconds;
                }
            }
            catch (Exception)
            {
                return -1; // exited, or protected process
            }
        }

        private static void Snapshot(Dictionary<int, int> parentOf, Dictionary<int, string> nameOf)
        {
            IntPtr snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if (snap == new IntPtr(-1))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            try
            {
                PROCESSENTRY32W entry = new PROCESSENTRY32W();
                entry.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32W));
                bool ok = Process32First(snap, ref entry);
                while (ok)
                {
                    int pid = (int)entry.th32ProcessID;
                    parentOf[pid] = (int)entry.th32ParentProcessID;
                    nameOf[pid] = entry.szExeFile;
                    ok = Process32Next(snap, ref entry);
                }
            }
            finally
            {
                CloseHandle(snap);
            }
        }
    }
}
