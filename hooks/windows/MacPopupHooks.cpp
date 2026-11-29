// MacPopupHooks.exe: the hooks package's helper in Windows (a Parallels VM), for MacPopup's text hooks. The Mac helper
// (hooks/mac, macpopup-hooks) starts it through prlctl (copied from the VM's shared folder to
// %LOCALAPPDATA%\MacPopupHooks first), or the user opens it (from the shared folder, or the zip MacPopup saves): then
// MacPopupHooks.json beside it gives the Mac's addresses and the token. It connects to the Mac helper and stays: if
// that goes away it connects again every 2 s, keeping LunaHost and the games it's connected to (LunaHook leaves a game
// when this helper ends). Its icon in the taskbar's notification area shows whether it's connected; right-clicking it
// offers Start with Windows (HKCU Run, with --startup) and Quit.
//
//   MacPopupHooks.exe [--mac <address>:<port> --token <token>]
//   MacPopupHooks.exe --startup              as opened by hand, without its notifications (started with Windows)
//   MacPopupHooks.exe --inject <pid> <dll>   loads a DLL into a process (MacPopupHooks32.exe for 32-bit ones);
//                                            exit code 0, or 5 when the process needs administrator rights
//
// The connection carries JSON, one object per line. The helper first sends {"hello": "MacPopupHooks", "token",
// "protocol", "version", "address"} (protocol: windowsProtocol below; version: the hooks package's; address: its own on
// the VM's network), then events; the Mac helper sends commands:
//   {"cmd": "processes"}                 → {"event": "processes", "processes": [{"pid", "name", "path", "bits", "arch",
//                                        "titles"}, …]}: arch is x86, x64 or arm64 (the code it runs, "" when unknown),
//                                        titles those of its visible windows
//   {"cmd": "luna", "pid"}               LunaHook for the process: LunaHost (LunaTranslator's LunaHost64.dll, started as
//                                        LunaTranslator does in texthook.py) connects to it, after loading LunaHook32/64.dll
//                                        into it if needed; then LunaHost's callbacks as events: connect, disconnect,
//                                        thread, threadRemoved, output, info, hookInserted, emulatedGame. An ARM64
//                                        program can't load LunaHook's DLLs: injectFailed with "reason": "arm64"
//   {"cmd": "insertHookCode", "pid", "code"}, {"cmd": "detach", "pid"}
//   {"cmd": "removeHookCode", "pid", "code"}  removes the hook code's hooks from the process, at every address
//                                        LunaHost gave for it while this helper ran (hookInserted, threads' tp[1]),
//                                        as LunaTranslator's Luna_RemoveHook: their threads go with them
//                                        (threadRemoved); → {"event": "hookCodeRemoved", "pid", "code", "hooks"}
//   {"cmd": "frida"}                     starts frida-server (beside the helper) on the helper's address, port 47111,
//                                        with the token: → {"event": "frida", "address", "port"}; with "fresh": true,
//                                        a running one is ended first, and with it the Agent scripts it left in games
//                                        (sessions it kept for a Mac that went away without ending them)
//   {"cmd": "quit"}
// and {"event": "quitInWindows"} when it's quit from its tray icon.

#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <shellapi.h>
#include <tlhelp32.h>

#include <cstdint>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>
#include <algorithm>

static std::wstring directory;  // the helper's folder, with LunaHost64.dll etc.
static std::string token;
// How this helper and the Mac helper work together (VM.windowsProtocol in hooks/mac): raised when they no longer can
// with one of another package.
static const int windowsProtocol = 1;

// MARK: Strings and JSON

static std::string utf8(const wchar_t *text)
{
    if (!text)
        return "";
    int size = WideCharToMultiByte(CP_UTF8, 0, text, -1, nullptr, 0, nullptr, nullptr);
    std::string result(size > 0 ? size - 1 : 0, '\0');
    if (size > 1)
        WideCharToMultiByte(CP_UTF8, 0, text, -1, result.data(), size, nullptr, nullptr);
    return result;
}

static std::wstring wide(const std::string &text)
{
    int size = MultiByteToWideChar(CP_UTF8, 0, text.c_str(), -1, nullptr, 0);
    std::wstring result(size > 0 ? size - 1 : 0, L'\0');
    if (size > 1)
        MultiByteToWideChar(CP_UTF8, 0, text.c_str(), -1, result.data(), size);
    return result;
}

static std::string quote(const std::string &text)
{
    std::string result = "\"";
    for (unsigned char c : text)
    {
        switch (c)
        {
        case '"': result += "\\\""; break;
        case '\\': result += "\\\\"; break;
        case '\n': result += "\\n"; break;
        case '\r': result += "\\r"; break;
        case '\t': result += "\\t"; break;
        default:
            if (c < 0x20)
            {
                char escape[8];
                snprintf(escape, sizeof escape, "\\u%04x", c);
                result += escape;
            }
            else
                result += (char)c;
        }
    }
    return result + "\"";
}

static std::string quote(const wchar_t *text) { return quote(utf8(text)); }

// A command's string or number field (commands are flat objects).
static bool field(const std::string &json, const char *name, std::string &value)
{
    std::string key = std::string("\"") + name + "\"";
    size_t at = json.find(key);
    if (at == std::string::npos)
        return false;
    at = json.find_first_not_of(" \t:", at + key.size());
    if (at == std::string::npos)
        return false;
    value.clear();
    if (json[at] != '"')
    {
        size_t end = json.find_first_of(",} \t", at);
        value = json.substr(at, end == std::string::npos ? std::string::npos : end - at);
        return true;
    }
    for (size_t i = at + 1; i < json.size(); i++)
    {
        char c = json[i];
        if (c == '"')
            return true;
        if (c != '\\' || i + 1 >= json.size())
        {
            value += c;
            continue;
        }
        c = json[++i];
        switch (c)
        {
        case 'n': value += '\n'; break;
        case 'r': value += '\r'; break;
        case 't': value += '\t'; break;
        case 'u':
            if (i + 4 < json.size())
            {
                wchar_t unit[2] = {(wchar_t)strtoul(json.substr(i + 1, 4).c_str(), nullptr, 16), 0};
                i += 4;
                // A surrogate pair.
                if (unit[0] >= 0xD800 && unit[0] < 0xDC00 && i + 6 < json.size() && json[i + 1] == '\\' && json[i + 2] == 'u')
                {
                    wchar_t pair[3] = {unit[0], (wchar_t)strtoul(json.substr(i + 3, 4).c_str(), nullptr, 16), 0};
                    i += 6;
                    value += utf8(pair);
                }
                else
                    value += utf8(unit);
            }
            break;
        default: value += c;
        }
    }
    return false;
}

// MARK: Connection to the Mac helper

static std::mutex sendLock;
static SOCKET connection = INVALID_SOCKET;

static void send(const std::string &json)
{
    std::lock_guard<std::mutex> guard(sendLock);
    if (connection == INVALID_SOCKET)
        return;
    std::string line = json + "\n";
    for (size_t sent = 0; sent < line.size();)
    {
        int n = ::send(connection, line.data() + sent, (int)(line.size() - sent), 0);
        if (n <= 0)
            return;
        sent += n;
    }
}

static std::string ownAddress;
static std::mutex processesLock;
static std::set<DWORD> connected;
static std::set<DWORD> requested;  // LunaHook asked for, connected or not yet
// Each process's hooks by hook code: the addresses LunaHost gave, to remove them.
static std::map<DWORD, std::map<std::wstring, std::set<uint64_t>>> hookAddresses;
static void quit();

// MARK: Loading DLLs into processes

// 0 when loaded, 5 when the process can't be opened without administrator rights, 1 otherwise.
static int injectHere(DWORD pid, const std::wstring &dll)
{
    HANDLE process = OpenProcess(PROCESS_CREATE_THREAD | PROCESS_QUERY_INFORMATION | PROCESS_VM_OPERATION | PROCESS_VM_WRITE | PROCESS_VM_READ, FALSE, pid);
    if (!process)
        return GetLastError() == ERROR_ACCESS_DENIED ? 5 : 1;
    size_t size = (dll.size() + 1) * sizeof(wchar_t);
    void *remote = VirtualAllocEx(process, nullptr, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    int result = 1;
    if (remote && WriteProcessMemory(process, remote, dll.c_str(), size, nullptr))
    {
        auto load = (LPTHREAD_START_ROUTINE)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "LoadLibraryW");
        HANDLE thread = CreateRemoteThread(process, nullptr, 0, load, remote, 0, nullptr);
        if (thread)
        {
            DWORD code = 0;
            if (WaitForSingleObject(thread, 15000) == WAIT_OBJECT_0 && GetExitCodeThread(thread, &code) && code)
                result = 0;
            CloseHandle(thread);
        }
        else if (GetLastError() == ERROR_ACCESS_DENIED)
            result = 5;
    }
    if (remote)
        VirtualFreeEx(process, remote, 0, MEM_RELEASE);
    CloseHandle(process);
    return result;
}

// Runs a helper (MacPopupHooks.exe or MacPopupHooks32.exe) with --inject, elevated if asked (Windows asks the user).
static int injectWith(const std::wstring &program, DWORD pid, const std::wstring &dll, bool elevated)
{
    std::wstring parameters = L"--inject " + std::to_wstring(pid) + L" \"" + dll + L"\"";
    SHELLEXECUTEINFOW info = {sizeof info};
    info.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NO_CONSOLE;
    info.lpVerb = elevated ? L"runas" : L"open";
    info.lpFile = program.c_str();
    info.lpParameters = parameters.c_str();
    info.nShow = SW_HIDE;
    if (!ShellExecuteExW(&info) || !info.hProcess)
        return 1;
    DWORD code = 1;
    WaitForSingleObject(info.hProcess, 60000);
    GetExitCodeProcess(info.hProcess, &code);
    CloseHandle(info.hProcess);
    return (int)code;
}

static int bits(DWORD pid)
{
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process)
        return 0;
    BOOL wow64 = FALSE;
    IsWow64Process(process, &wow64);
    CloseHandle(process);
    return wow64 ? 32 : 64;
}

// The code a process runs: x86, x64 or arm64 (an x64 program emulated on Windows on Arm is x64), "" when it can't be
// told. GetProcessInformation's ProcessMachineTypeInfo is Windows 11's; before, ARM64 programs don't run under
// Parallels on a Mac anyway, so IsWow64Process tells x86 from x64.
static std::string arch(DWORD pid)
{
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process)
        return "";
    std::string result;
    using Query = BOOL(WINAPI *)(HANDLE, PROCESS_INFORMATION_CLASS, LPVOID, DWORD);
    auto query = (Query)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "GetProcessInformation");
    PROCESS_MACHINE_INFORMATION machine = {};
    if (query && query(process, ProcessMachineTypeInfo, &machine, sizeof machine))
    {
        switch (machine.ProcessMachine)
        {
        case IMAGE_FILE_MACHINE_I386: result = "x86"; break;
        case IMAGE_FILE_MACHINE_AMD64: result = "x64"; break;
        case IMAGE_FILE_MACHINE_ARM64: result = "arm64"; break;
        }
    }
    else
    {
        BOOL wow64 = FALSE;
        if (IsWow64Process(process, &wow64))
            result = wow64 ? "x86" : "x64";
    }
    CloseHandle(process);
    return result;
}

// LunaHook into the game, as LunaTranslator's start_unsafe/injectdll: without, then with administrator rights.
static void inject(DWORD pid)
{
    if (arch(pid) == "arm64")
    {
        {
            std::lock_guard<std::mutex> guard(processesLock);
            requested.erase(pid);
        }
        send("{\"event\":\"injectFailed\",\"pid\":" + std::to_string(pid) + ",\"reason\":\"arm64\"}");
        return;
    }
    int width = bits(pid);
    std::wstring dll = directory + (width == 32 ? L"\\LunaHook32.dll" : L"\\LunaHook64.dll");
    std::wstring program = directory + (width == 32 ? L"\\MacPopupHooks32.exe" : L"\\MacPopupHooks.exe");
    int result = width == 32 ? injectWith(program, pid, dll, false) : injectHere(pid, dll);
    if (result == 5)
    {
        send("{\"event\":\"injecting\",\"pid\":" + std::to_string(pid) + ",\"elevated\":true}");
        result = injectWith(program, pid, dll, true);
    }
    if (result != 0)
    {
        // So that asking again tries again.
        std::lock_guard<std::mutex> guard(processesLock);
        requested.erase(pid);
    }
    send("{\"event\":\"" + std::string(result == 0 ? "injected" : "injectFailed") + "\",\"pid\":" + std::to_string(pid) + ",\"path\":" + quote(dll.c_str()) + "}");
}

// MARK: LunaHost (LunaHostDll.cpp's C API)

struct ThreadParam
{
    DWORD processId;
    uint64_t addr, ctx, ctx2;
};

static std::string threadJSON(const wchar_t *hc, const char *hn, ThreadParam tp)
{
    return "\"hc\":" + quote(hc) + ",\"hn\":" + quote(hn ? hn : "") + ",\"tp\":[" + std::to_string(tp.processId) + ",\"" +
           std::to_string(tp.addr) + "\",\"" + std::to_string(tp.ctx) + "\",\"" + std::to_string(tp.ctx2) + "\"]";
}


static void onConnect(DWORD pid)
{
    {
        std::lock_guard<std::mutex> guard(processesLock);
        connected.insert(pid);
    }
    send("{\"event\":\"connect\",\"pid\":" + std::to_string(pid) + "}");
}
static void onDisconnect(DWORD pid)
{
    {
        std::lock_guard<std::mutex> guard(processesLock);
        connected.erase(pid);
        requested.erase(pid);
        hookAddresses.erase(pid);
    }
    send("{\"event\":\"disconnect\",\"pid\":" + std::to_string(pid) + "}");
}
static void onThread(const wchar_t *hc, const char *hn, ThreadParam tp, bool embedable)
{
    if (hc && *hc)
    {
        std::lock_guard<std::mutex> guard(processesLock);
        hookAddresses[tp.processId][hc].insert(tp.addr);
    }
    send("{\"event\":\"thread\"," + threadJSON(hc, hn, tp) + ",\"embedable\":" + (embedable ? "true" : "false") + "}");
}
static void onThreadRemoved(const wchar_t *hc, const char *hn, ThreadParam tp)
{
    send("{\"event\":\"threadRemoved\"," + threadJSON(hc, hn, tp) + "}");
}
static void onOutput(const wchar_t *hc, const char *hn, ThreadParam tp, const wchar_t *text)
{
    send("{\"event\":\"output\"," + threadJSON(hc, hn, tp) + ",\"text\":" + quote(text) + "}");
}
static void onInfo(int type, const wchar_t *text)
{
    send("{\"event\":\"info\",\"type\":" + std::to_string(type) + ",\"text\":" + quote(text) + "}");
}
static void onHookInserted(DWORD pid, uint64_t address, const wchar_t *hc)
{
    if (hc && *hc)
    {
        std::lock_guard<std::mutex> guard(processesLock);
        hookAddresses[pid][hc].insert(address);
    }
    send("{\"event\":\"hookInserted\",\"pid\":" + std::to_string(pid) + ",\"address\":\"" + std::to_string(address) + "\",\"hc\":" + quote(hc) + "}");
}
// Embedding translations into the game: not used.
static void onEmbed(const wchar_t *, ThreadParam) {}
// Translating LunaHook's own messages: none (it then keeps them as they are).
static wchar_t *onI18N(const wchar_t *) { return nullptr; }
static void onEmulatedGame(const wchar_t *id, const wchar_t *title, const wchar_t *version)
{
    send("{\"event\":\"emulatedGame\",\"id\":" + quote(id) + ",\"title\":" + quote(title) + ",\"version\":" + quote(version) + "}");
}

static HMODULE host;
template <typename F>
static F function(const char *name) { return (F)GetProcAddress(host, name); }

static bool startLuna()
{
    if (host)
        return true;
    host = LoadLibraryW((directory + L"\\LunaHost64.dll").c_str());
    if (!host)
        return false;
    function<void (*)(void *, void *, void *, void *, void *, void *, void *, void *, void *, void *)>("Luna_Start")(
        (void *)onConnect, (void *)onDisconnect, (void *)onThread, (void *)onThreadRemoved, (void *)onOutput, (void *)onInfo,
        (void *)onHookInserted, (void *)onEmbed, (void *)onI18N, (void *)onEmulatedGame);
    function<void (*)()>("Luna_ResetLang")();
    // textthreaddelay, codepage_value, maxBufferSize, maxHistorySize, and no PC hooks: LunaTranslator's defaults.
    function<void (*)(int, int, int, int, bool)>("Luna_Settings")(500, 932, 3000, 1000000, false);
    return true;
}

// MARK: frida-server

static HANDLE fridaJob;
static const int fridaPort = 47111;

static bool listening(const std::string &address, int port)
{
    SOCKET probe = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    sockaddr_in target = {};
    target.sin_family = AF_INET;
    target.sin_port = htons(port);
    inet_pton(AF_INET, address.c_str(), &target.sin_addr);
    bool result = connect(probe, (sockaddr *)&target, sizeof target) == 0;
    closesocket(probe);
    return result;
}

static void startFrida(bool fresh)
{
    static std::mutex lock;
    std::lock_guard<std::mutex> guard(lock);
    if (fresh && fridaJob)
    {
        TerminateJobObject(fridaJob, 0);
        CloseHandle(fridaJob);
        fridaJob = nullptr;
        for (int i = 0; i < 50 && listening(ownAddress, fridaPort); i++)
            Sleep(100);
    }
    if (!fridaJob)
    {
        // In a job ending with the helper, so frida-server doesn't outlive it.
        fridaJob = CreateJobObjectW(nullptr, nullptr);
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {};
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(fridaJob, JobObjectExtendedLimitInformation, &limits, sizeof limits);
        std::wstring program = directory + L"\\frida-server.exe";
        std::wstring commandLine = L"\"" + program + L"\" -l " + wide(ownAddress) + L":" + std::to_wstring(fridaPort) + L" --token " + wide(token);
        STARTUPINFOW startup = {sizeof startup};
        PROCESS_INFORMATION info = {};
        if (!CreateProcessW(program.c_str(), commandLine.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW | CREATE_SUSPENDED, nullptr, directory.c_str(), &startup, &info))
        {
            send("{\"event\":\"fridaFailed\",\"error\":" + std::to_string(GetLastError()) + "}");
            CloseHandle(fridaJob);
            fridaJob = nullptr;
            return;
        }
        AssignProcessToJobObject(fridaJob, info.hProcess);
        ResumeThread(info.hThread);
        CloseHandle(info.hThread);
        CloseHandle(info.hProcess);
    }
    for (int i = 0; i < 100 && !listening(ownAddress, fridaPort); i++)
        Sleep(100);
    send("{\"event\":\"frida\",\"address\":" + quote(ownAddress) + ",\"port\":" + std::to_string(fridaPort) + "}");
}

// MARK: Commands

// The titles of each process's visible top-level windows (not tool windows), by pid.
static BOOL CALLBACK addWindow(HWND window, LPARAM parameter)
{
    auto &titles = *(std::map<DWORD, std::vector<std::string>> *)parameter;
    if (!IsWindowVisible(window) || GetWindow(window, GW_OWNER) || (GetWindowLongW(window, GWL_EXSTYLE) & WS_EX_TOOLWINDOW))
        return TRUE;
    wchar_t title[512] = L"";
    if (GetWindowTextW(window, title, ARRAYSIZE(title)) == 0)
        return TRUE;
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    titles[pid].push_back(utf8(title));
    return TRUE;
}

static void processes()
{
    std::map<DWORD, std::vector<std::string>> titles;
    EnumWindows(addWindow, (LPARAM)&titles);
    std::string list;
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    PROCESSENTRY32W entry = {sizeof entry};
    for (BOOL more = Process32FirstW(snapshot, &entry); more; more = Process32NextW(snapshot, &entry))
    {
        wchar_t path[MAX_PATH * 2] = L"";
        DWORD size = ARRAYSIZE(path);
        HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, entry.th32ProcessID);
        if (process)
        {
            QueryFullProcessImageNameW(process, 0, path, &size);
            CloseHandle(process);
        }
        std::string windows;
        for (const std::string &title : titles[entry.th32ProcessID])
            windows += (windows.empty() ? "" : ",") + quote(title);
        list += std::string(list.empty() ? "" : ",") + "{\"pid\":" + std::to_string(entry.th32ProcessID) + ",\"name\":" + quote(entry.szExeFile) +
                ",\"path\":" + quote(path) + ",\"bits\":" + std::to_string(bits(entry.th32ProcessID)) + ",\"arch\":" + quote(arch(entry.th32ProcessID)) +
                ",\"titles\":[" + windows + "]}";
    }
    CloseHandle(snapshot);
    send("{\"event\":\"processes\",\"processes\":[" + list + "]}");
}

static void command(const std::string &line)
{
    std::string name, value;
    field(line, "cmd", name);
    DWORD pid = field(line, "pid", value) ? strtoul(value.c_str(), nullptr, 10) : 0;
    if (name == "processes")
        processes();
    else if (name == "luna")
    {
        if (!startLuna())
        {
            send("{\"event\":\"lunaFailed\",\"error\":" + std::to_string(GetLastError()) + "}");
            return;
        }
        bool known, asked;
        {
            std::lock_guard<std::mutex> guard(processesLock);
            known = connected.count(pid) > 0;
            asked = !requested.insert(pid).second;
        }
        if (known)
        {
            // Connected for an earlier Mac helper.
            send("{\"event\":\"connect\",\"pid\":" + std::to_string(pid) + "}");
            return;
        }
        // Connecting already (its connect event comes).
        if (asked)
            return;
        function<void (*)(DWORD)>("Luna_ConnectProcess")(pid);
        if (function<bool (*)(DWORD)>("Luna_CheckIfNeedInject")(pid))
            std::thread(inject, pid).detach();
    }
    else if (name == "insertHookCode" && host && field(line, "code", value))
        function<void (*)(DWORD, const wchar_t *)>("Luna_InsertHookCode")(pid, wide(value).c_str());
    else if (name == "removeHookCode" && host && field(line, "code", value))
    {
        std::set<uint64_t> addresses;
        {
            std::lock_guard<std::mutex> guard(processesLock);
            auto found = hookAddresses.find(pid);
            if (found != hookAddresses.end())
            {
                auto code = found->second.find(wide(value));
                if (code != found->second.end())
                {
                    addresses = code->second;
                    found->second.erase(code);
                }
            }
        }
        for (uint64_t address : addresses)
            function<void (*)(DWORD, uint64_t)>("Luna_RemoveHook")(pid, address);
        send("{\"event\":\"hookCodeRemoved\",\"pid\":" + std::to_string(pid) + ",\"code\":" + quote(value) +
             ",\"hooks\":" + std::to_string(addresses.size()) + "}");
    }
    else if (name == "detach" && host)
        function<void (*)(DWORD)>("Luna_DetachProcess")(pid);
    else if (name == "frida")
        std::thread(startFrida, field(line, "fresh", value) && value == "true").detach();
    else if (name == "quit")
        quit();
}

// MARK: The tray icon

static HWND window;
static NOTIFYICONDATAW tray = {sizeof tray};
static UINT taskbarCreated;
static bool connectedToMac;
static bool startedByHand;
enum
{
    WM_TRAY = WM_APP + 1,
    WM_STATUS,
    // From a helper the Mac started, taking this one's place.
    WM_REPLACED,
    MENU_STARTUP = 1,
    MENU_QUIT,
};
static const wchar_t *runKey = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";

static void updateTray(bool add)
{
    tray.hWnd = window;
    tray.uID = 1;
    tray.uFlags = NIF_ICON | NIF_TIP | NIF_MESSAGE;
    tray.uCallbackMessage = WM_TRAY;
    tray.hIcon = (HICON)LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(connectedToMac ? 1 : 2), IMAGE_ICON,
                                   GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), LR_DEFAULTCOLOR);
    wcscpy_s(tray.szTip, connectedToMac ? L"MacPopup Hooks: connected to MacPopup" : L"MacPopup Hooks: waiting for MacPopup on Mac");
    Shell_NotifyIconW(add ? NIM_ADD : NIM_MODIFY, &tray);
}

static void quit()
{
    Shell_NotifyIconW(NIM_DELETE, &tray);
    // frida-server ends with its job; LunaHook leaves the games by itself once its pipe to LunaHost breaks.
    ExitProcess(0);
}

static bool startsWithWindows()
{
    wchar_t value[MAX_PATH * 2];
    DWORD size = sizeof value;
    return RegGetValueW(HKEY_CURRENT_USER, runKey, L"MacPopupHooks", RRF_RT_REG_SZ, nullptr, value, &size) == ERROR_SUCCESS;
}

static void setStartsWithWindows(bool on)
{
    HKEY key;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, runKey, 0, KEY_SET_VALUE, &key) != ERROR_SUCCESS)
        return;
    if (on)
    {
        // MacPopupHooks.json beside it says where the Mac is.
        std::wstring command = L"\"" + directory + L"\\MacPopupHooks.exe\" --startup";
        RegSetValueExW(key, L"MacPopupHooks", 0, REG_SZ, (const BYTE *)command.c_str(), (DWORD)((command.size() + 1) * sizeof(wchar_t)));
    }
    else
        RegDeleteValueW(key, L"MacPopupHooks");
    RegCloseKey(key);
}

static LRESULT CALLBACK windowProcedure(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam)
{
    if (message == taskbarCreated)
    {
        // Explorer restarted: the icon is gone.
        updateTray(true);
        return 0;
    }
    switch (message)
    {
    case WM_STATUS:
        connectedToMac = wParam != 0;
        updateTray(false);
        return 0;
    case WM_REPLACED:
        quit();
        return 0;
    case WM_TRAY:
        if (LOWORD(lParam) == WM_RBUTTONUP || LOWORD(lParam) == WM_CONTEXTMENU || LOWORD(lParam) == WM_LBUTTONUP)
        {
            HMENU menu = CreatePopupMenu();
            AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, connectedToMac ? L"Connected to MacPopup" : L"Waiting for MacPopup on Mac");
            AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
            AppendMenuW(menu, MF_STRING | (startsWithWindows() ? MF_CHECKED : 0), MENU_STARTUP, L"Start with Windows");
            AppendMenuW(menu, MF_STRING, MENU_QUIT, L"Quit");
            POINT point;
            GetCursorPos(&point);
            // So the menu closes when clicking elsewhere.
            SetForegroundWindow(hwnd);
            int chosen = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_BOTTOMALIGN, point.x, point.y, 0, hwnd, nullptr);
            DestroyMenu(menu);
            if (chosen == MENU_STARTUP)
                setStartsWithWindows(!startsWithWindows());
            else if (chosen == MENU_QUIT)
            {
                send("{\"event\":\"quitInWindows\"}");
                quit();
            }
        }
        return 0;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}

// MARK: Connection

// connect, giving up after timeout ms (an address on another network can take 20 s to fail).
static bool connectWithin(SOCKET s, const sockaddr_in &target, int timeout)
{
    u_long nonBlocking = 1;
    ioctlsocket(s, FIONBIO, &nonBlocking);
    bool connected = connect(s, (const sockaddr *)&target, sizeof target) == 0;
    if (!connected && WSAGetLastError() == WSAEWOULDBLOCK)
    {
        fd_set writable, failed;
        FD_ZERO(&writable);
        FD_ZERO(&failed);
        FD_SET(s, &writable);
        FD_SET(s, &failed);
        timeval wait = {timeout / 1000, (timeout % 1000) * 1000};
        connected = select(0, nullptr, &writable, &failed, &wait) > 0 && FD_ISSET(s, &writable);
    }
    nonBlocking = 0;
    ioctlsocket(s, FIONBIO, &nonBlocking);
    return connected;
}

static void serve(std::vector<std::string> addresses, int port)
{
    WSADATA data;
    WSAStartup(MAKEWORD(2, 2), &data);
    for (;; Sleep(2000))
        for (const std::string &address : addresses)
        {
            SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
            sockaddr_in target = {};
            target.sin_family = AF_INET;
            target.sin_port = htons(port);
            if (inet_pton(AF_INET, address.c_str(), &target.sin_addr) != 1 || !connectWithin(s, target, 1000))
            {
                closesocket(s);
                continue;
            }
            // The address that answered first next time (a copy: address is in the vector being changed).
            const std::string answered = address;
            addresses.erase(std::find(addresses.begin(), addresses.end(), answered));
            addresses.insert(addresses.begin(), answered);
            sockaddr_in own = {};
            int size = sizeof own;
            getsockname(s, (sockaddr *)&own, &size);
            char text[INET_ADDRSTRLEN] = "";
            inet_ntop(AF_INET, &own.sin_addr, text, sizeof text);
            ownAddress = text;
            {
                std::lock_guard<std::mutex> guard(sendLock);
                connection = s;
            }
            send("{\"hello\":\"MacPopupHooks\",\"token\":" + quote(token) + ",\"protocol\":" + std::to_string(windowsProtocol)
                 + ",\"version\":" + quote(MACPOPUP_HOOKS_VERSION) + ",\"address\":" + quote(ownAddress) + "}");
            PostMessageW(window, WM_STATUS, 1, 0);
            std::string pending;
            char buffer[4096];
            for (int n; (n = recv(s, buffer, sizeof buffer, 0)) > 0;)
            {
                pending.append(buffer, n);
                for (size_t end; (end = pending.find('\n')) != std::string::npos; pending.erase(0, end + 1))
                    command(pending.substr(0, end));
            }
            {
                std::lock_guard<std::mutex> guard(sendLock);
                connection = INVALID_SOCKET;
            }
            closesocket(s);
            PostMessageW(window, WM_STATUS, 0, 0);
            break;
        }
}

// MacPopupHooks.json beside the helper (written by the Mac helper): {"mac": [addresses], "port", "token"}.
static bool readConfig(std::vector<std::string> &addresses, int &port)
{
    HANDLE file = CreateFileW((directory + L"\\MacPopupHooks.json").c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, 0, nullptr);
    if (file == INVALID_HANDLE_VALUE)
        return false;
    std::string json(65536, '\0');
    DWORD size = 0;
    ReadFile(file, json.data(), (DWORD)json.size(), &size, nullptr);
    CloseHandle(file);
    json.resize(size);
    std::string value;
    if (field(json, "port", value))
        port = atoi(value.c_str());
    if (token.empty())
        field(json, "token", token);
    size_t at = json.find("\"mac\"");
    size_t open = at == std::string::npos ? at : json.find('[', at);
    size_t close = open == std::string::npos ? open : json.find(']', open);
    for (size_t i = open; close != std::string::npos && (i = json.find('"', i + 1)) < close;)
    {
        size_t end = json.find('"', i + 1);
        addresses.push_back(json.substr(i + 1, end - i - 1));
        i = end;
    }
    return !addresses.empty() && !token.empty();
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE, PWSTR, int)
{
    // Handles inherited from whoever started it (prlctl exec waits for them to close).
    for (DWORD which : {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE})
    {
        HANDLE handle = GetStdHandle(which);
        if (handle && handle != INVALID_HANDLE_VALUE)
            CloseHandle(handle);
        SetStdHandle(which, nullptr);
    }
    int count = 0;
    wchar_t **arguments = CommandLineToArgvW(GetCommandLineW(), &count);
    wchar_t path[MAX_PATH * 2];
    GetModuleFileNameW(nullptr, path, ARRAYSIZE(path));
    directory = path;
    directory.erase(directory.rfind(L'\\'));

    if (count == 4 && std::wstring(arguments[1]) == L"--inject")
        return injectHere(wcstoul(arguments[2], nullptr, 10), arguments[3]);

    // The Mac helper's prlctl gives the Mac and the token; opened by hand, MacPopupHooks.json beside it does.
    std::vector<std::string> addresses;
    int port = 47110;
    for (int i = 1; i + 1 < count; i += 2)
    {
        std::wstring name = arguments[i];
        if (name == L"--mac")
        {
            std::string mac = utf8(arguments[i + 1]);
            size_t colon = mac.rfind(':');
            addresses.push_back(mac.substr(0, colon));
            if (colon != std::string::npos)
                port = atoi(mac.c_str() + colon + 1);
        }
        else if (name == L"--token")
            token = utf8(arguments[i + 1]);
    }
    startedByHand = addresses.empty();
    // (Older Run values have no arguments: those show the notifications.)
    bool atStartup = count == 2 && std::wstring(arguments[1]) == L"--startup";
    if (startedByHand && !readConfig(addresses, port))
    {
        MessageBoxW(nullptr, L"MacPopupHooks.json wasn\u2019t found beside MacPopupHooks.exe.\n\n"
                             L"Extract the entire zip saved by MacPopup (Settings \u2192 Text Hooks \u2192 "
                             L"Save Windows Helper\u2026) and open MacPopupHooks.exe from that folder. That file tells the helper where MacPopup is.",
                    L"MacPopup Hooks", MB_ICONWARNING);
        return 2;
    }
    // One helper per user session. A second one opened by hand leaves it to the first (which connects by itself); one
    // the Mac started takes the first one's place, which may be another copy, from another package, or with another
    // Mac's token.
    // Owned by this thread (the main one, which lasts as long as the helper), when this is the first.
    HANDLE single = CreateMutexW(nullptr, TRUE, L"Local\\MacPopupHooks");
    if (GetLastError() == ERROR_ALREADY_EXISTS)
    {
        if (startedByHand)
        {
            if (atStartup)
                return 0;
            MessageBoxW(nullptr, L"MacPopup Hooks is already running. Look for its icon in the taskbar\u2019s notification area (right-click it to quit).",
                        L"MacPopup Hooks", MB_ICONINFORMATION);
            return 0;
        }
        HWND other = FindWindowW(L"MacPopupHooks", nullptr);
        if (other)
            PostMessageW(other, WM_REPLACED, 0, 0);
        // Its mutex is released when it ends. A copy older than WM_REPLACED (or stuck) is ended.
        DWORD waited = WaitForSingleObject(single, 5000);
        if (waited != WAIT_OBJECT_0 && waited != WAIT_ABANDONED && other)
        {
            DWORD pid = 0;
            GetWindowThreadProcessId(other, &pid);
            if (HANDLE process = pid ? OpenProcess(PROCESS_TERMINATE | SYNCHRONIZE, FALSE, pid) : nullptr)
            {
                TerminateProcess(process, 0);
                WaitForSingleObject(process, 5000);
                CloseHandle(process);
            }
            waited = WaitForSingleObject(single, 5000);
        }
        if (waited != WAIT_OBJECT_0 && waited != WAIT_ABANDONED)
            return 0;
    }

    WNDCLASSW windowClass = {};
    windowClass.lpfnWndProc = windowProcedure;
    windowClass.hInstance = instance;
    windowClass.lpszClassName = L"MacPopupHooks";
    RegisterClassW(&windowClass);
    window = CreateWindowW(L"MacPopupHooks", L"MacPopup Hooks", 0, 0, 0, 0, 0, nullptr, nullptr, instance, nullptr);
    taskbarCreated = RegisterWindowMessageW(L"TaskbarCreated");
    updateTray(true);
    if (startedByHand && !atStartup)
    {
        // Something to see after opening it.
        tray.uFlags = NIF_INFO;
        wcscpy_s(tray.szInfoTitle, L"MacPopup Hooks is running");
        wcscpy_s(tray.szInfo, L"Games in Windows can now send their text to MacPopup. Right-click this icon to quit.");
        tray.dwInfoFlags = NIIF_INFO;
        Shell_NotifyIconW(NIM_MODIFY, &tray);
    }

    std::thread(serve, addresses, port).detach();
    MSG message;
    while (GetMessageW(&message, nullptr, 0, 0) > 0)
    {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    return 0;
}
