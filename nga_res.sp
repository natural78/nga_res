/**
 * nga_res.sp — NGA Round End Sounds  v1.3.0
 *
 * Shuffle-bag randomization: every sound plays exactly once before any
 * repeats. Reads the same config format as the RoundEndSound plugin.
 *
 * Config format (res_list.cfg):
 *   path/to/sound.mp3=TEAM   (TEAM = T | CT | BOTH)
 *   // comment lines ignored
 *
 * CVars:
 *   nga_res_enable         — 0/1 toggle (default 1)
 *   nga_res_delay          — seconds after round_end before sound plays (default 0.3)
 *   nga_res_soundlist      — relative path to sound list from SourceMod folder
 *   nga_res_extra_delay_en — 0/1 accept NGA_RES_RequestDelay() / RequestDelayForSound()
 *                            calls from other plugins (default 1)
 *   nga_res_delay_cfg      — relative path to the duration lookup table
 *                            (default configs/nga_res_delays.cfg)
 *
 * ── Inter-plugin native system ────────────────────────────────────────────────
 *
 * Other plugins (LSS, quake bridge, …) can delay the round-end sound so that
 * their own sound clip finishes playing before nga_res kicks in.  Two natives
 * are exposed; both are optional from the caller's side (MarkNativeAsOptional).
 *
 * NGA_RES_RequestDelay(float seconds)
 *   Classic call.  Simply requests that nga_res waits at least `seconds` extra
 *   after round_end.  The maximum of all requests within the same round wins.
 *   Use this when you already know the delay you need (e.g. a hard-coded 3.5 s).
 *
 * NGA_RES_RequestDelayForSound(const char[] soundPath, float fallbackSeconds)
 *   Smart call.  Looks up `soundPath` in g_mDurations (loaded from
 *   nga_res_delays.cfg) to find its measured duration, then uses that as the
 *   extra delay.  If the path is not in the table, falls back to fallbackSeconds.
 *   This keeps delay values in one central config rather than scattered across
 *   multiple plugins.
 *
 * Both natives respect the nga_res_extra_delay_en cvar — if that is 0, both
 * calls are silently ignored.  The accumulated delay is reset to 0.0 after each
 * round-end sound fires.
 *
 * Registration:
 *   nga_res registers itself as library "nga_res" so callers can check
 *   LibraryExists("nga_res") before calling, e.g.:
 *     if (LibraryExists("nga_res"))
 *         NGA_RES_RequestDelayForSound("SchuWiClan.de/quake/headshot.mp3", 2.0);
 *
 * Author:  Natural
 * Version: 1.4.1
 */

#include <sourcemod>
#include <sdktools>
#include <clientprefs>

#pragma semicolon 1
#pragma newdecls required

#define VERSION    "1.4.1"
#define MAX_SOUNDS 512
#define SNDPATH    256

public Plugin myinfo = {
    name        = "NGA Round End Sounds",
    author      = "Natural",
    description = "Shuffle-bag round-end sounds — no repeats until all played",
    version     = VERSION,
    url         = "https://wi.natural.yt"
};

// ── Sound table ───────────────────────────────────────────────────────────────
char g_Sound[MAX_SOUNDS][SNDPATH];
int  g_Team [MAX_SOUNDS];   // 0=BOTH  2=T  3=CT
int  g_Total;

// ── Shuffle bag ───────────────────────────────────────────────────────────────
int  g_Bag    [MAX_SOUNDS]; // indices into g_Sound[]
int  g_BagSize;
int  g_BagPos;
int  g_LastWinner;          // 0=undefined  2=T  3=CT
int  g_LastPlayed = -1;     // index of last played sound (for anti-repeat)

// ── Per-player mute preference ────────────────────────────────────────────────
bool   g_bMuted[MAXPLAYERS + 1];
Cookie g_hCookieMuted;

// ── Duration map (loaded from nga_res_delays.cfg) ─────────────────────────────
// Maps "SchuWiClan.de/quake/headshot.mp3" → 1.7 (float stored as bits in StringMap)
// Used by NGA_RES_RequestDelayForSound() to find the measured clip duration.
StringMap g_mDurations;

// ── CVars / misc ──────────────────────────────────────────────────────────────
ConVar g_cvEnable;
ConVar g_cvDelay;
ConVar g_cvList;
ConVar g_cvExtraDelayEn;
ConVar g_cvDelayCfg;        // path to the duration lookup table

Handle g_hTimer;

// g_fExtraDelay: accumulated extra wait requested by other plugins via the
// two RequestDelay natives.  Reset to 0.0 each time a round-end sound fires.
// We take the maximum of all requests — safe to call from multiple plugins.
float  g_fExtraDelay;

// ── Native registration ───────────────────────────────────────────────────────
// Called by SourceMod before OnPluginStart so that callers loading after us
// still see the natives declared early enough in the load sequence.
public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
    // Classic delay request — kept for full backward compatibility with any
    // plugin already calling NGA_RES_RequestDelay().
    CreateNative("NGA_RES_RequestDelay",         Native_RequestDelay);

    // Smart delay request — looks up sound duration in the config table.
    CreateNative("NGA_RES_RequestDelayForSound",  Native_RequestDelayForSound);

    // Registering the library lets callers use LibraryExists("nga_res").
    RegPluginLibrary("nga_res");
    return APLRes_Success;
}

// ── Native: NGA_RES_RequestDelay ─────────────────────────────────────────────
// Params: (float seconds)
// Adds `seconds` to the extra delay pool.  We store the maximum of all
// requests so multiple plugins can each declare their need independently.
public any Native_RequestDelay(Handle plugin, int numParams)
{
    if (!g_cvExtraDelayEn.BoolValue)
        return 0;

    // GetNativeCell returns an int-width cell; reinterpret as float.
    float req = view_as<float>(GetNativeCell(1));
    if (req > g_fExtraDelay)
        g_fExtraDelay = req;

    return 0;
}

// ── Native: NGA_RES_RequestDelayForSound ─────────────────────────────────────
// Params: (const char[] soundPath, float fallbackSeconds)
// Looks up soundPath in g_mDurations.  If found, uses the measured duration;
// otherwise falls back to fallbackSeconds.  Either way, applies the max logic.
public any Native_RequestDelayForSound(Handle plugin, int numParams)
{
    if (!g_cvExtraDelayEn.BoolValue)
        return 0;

    // Read the sound path string from the native call.
    int   len;
    GetNativeStringLength(1, len);
    char[] snd = new char[len + 1];
    GetNativeString(1, snd, len + 1);

    float fallback = view_as<float>(GetNativeCell(2));
    float duration = fallback; // default if not found in table

    if (g_mDurations != null)
    {
        // GetValue stores the float as the int-width cell — cast it back.
        any stored;
        if (g_mDurations.GetValue(snd, stored))
            duration = view_as<float>(stored);
    }

    if (duration > g_fExtraDelay)
        g_fExtraDelay = duration;

    return 0;
}

// ── Plugin start ──────────────────────────────────────────────────────────────
public void OnPluginStart()
{
    g_cvEnable = CreateConVar("nga_res_enable", "1",
        "Enable round end sounds (0=off, 1=on)", _, true, 0.0, true, 1.0);

    g_cvDelay = CreateConVar("nga_res_delay", "0.3",
        "Seconds after round_end before sound plays", _, true, 0.0, true, 15.0);

    g_cvList = CreateConVar("nga_res_soundlist",
        "configs/res_list.cfg",
        "Path to sound list, relative to SourceMod folder (addons/sourcemod/)");

    g_cvExtraDelayEn = CreateConVar("nga_res_extra_delay_en", "1",
        "Accept NGA_RES_RequestDelay/ForSound() calls from other plugins (0=off, 1=on)",
        _, true, 0.0, true, 1.0);

    // Path to the duration lookup table.  Changing this cvar live triggers a reload.
    g_cvDelayCfg = CreateConVar("nga_res_delay_cfg",
        "configs/nga_res_delays.cfg",
        "Path to sound-duration lookup table, relative to SourceMod folder");

    // Hook cvar changes so the admin can swap configs without a map change.
    g_cvList.AddChangeHook(OnListChange);
    g_cvDelayCfg.AddChangeHook(OnDelayCfgChange);

    HookEvent("round_end", OnRoundEnd);

    g_hCookieMuted = RegClientCookie("nga_res_muted",
        "Player has muted round end sounds", CookieAccess_Public);

    // basetriggers routes !res and /res → sm_res automatically
    RegConsoleCmd("sm_res", Command_ToggleRes, "Toggle round end sounds on/off");
    RegConsoleCmd("sm_sounds", Command_ToggleRes, "Toggle round end sounds on/off");

    AutoExecConfig(true, "nga_res");
}

public void OnClientDisconnect(int client)
{
    g_bMuted[client] = false;
}

public void OnClientCookiesCached(int client)
{
    char val[4];
    GetClientCookie(client, g_hCookieMuted, val, sizeof(val));
    g_bMuted[client] = StrEqual(val, "1");
}

public Action Command_ToggleRes(int client, int args)
{
    if (client == 0) return Plugin_Handled;
    g_bMuted[client] = !g_bMuted[client];
    SetClientCookie(client, g_hCookieMuted, g_bMuted[client] ? "1" : "0");
    if (g_bMuted[client])
        PrintToChat(client, " \x04[RES]\x01 Runden-Sounds \x02deaktiviert\x01. Tippe \x03!res\x01 zum Aktivieren.");
    else
        PrintToChat(client, " \x04[RES]\x01 Runden-Sounds \x04aktiviert\x01. Tippe \x03!res\x01 zum Deaktivieren.");
    return Plugin_Handled;
}

public void OnMapStart()
{
    // Reload both configs fresh on every map.
    LoadSounds();
    LoadDurations();

    g_BagPos     = g_BagSize;  // force bag rebuild on first round end
    g_LastWinner = 0;

    // Precache and register all sounds with the engine.
    // PrecacheSound lets the engine properly track and free sound resources
    // on map change, preventing accumulation across sessions.
    for (int i = 0; i < g_Total; i++)
    {
        PrecacheSound(g_Sound[i]);

        char dlpath[SNDPATH + 8];
        Format(dlpath, sizeof(dlpath), "sound/%s", g_Sound[i]);
        AddFileToDownloadsTable(dlpath);
    }
}

// ── Cvar change hooks ─────────────────────────────────────────────────────────
public void OnListChange(ConVar cv, const char[] oldVal, const char[] newVal)
{
    LoadSounds();
    g_BagPos = g_BagSize;      // force bag rebuild next round
}

public void OnDelayCfgChange(ConVar cv, const char[] oldVal, const char[] newVal)
{
    LoadDurations();
}

// ── Load sound list ───────────────────────────────────────────────────────────
void LoadSounds()
{
    g_Total = 0;

    char rel[PLATFORM_MAX_PATH];
    g_cvList.GetString(rel, sizeof(rel));

    char path[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, path, sizeof(path), "%s", rel);

    File f = OpenFile(path, "r");
    if (!f)
    {
        LogError("[nga_res] Cannot open sound list: %s", path);
        return;
    }

    char line[SNDPATH + 16];
    while (f.ReadLine(line, sizeof(line)))
    {
        TrimString(line);
        if (!line[0] || line[0] == '/' || line[0] == '#') continue;

        // Split on '='
        int eq = FindCharInString(line, '=');
        if (eq < 1) continue;

        // Null-terminate at '=' so strcopy reads only the path part
        line[eq] = '\0';

        char snd[SNDPATH];
        char tag[8];
        strcopy(snd, sizeof(snd), line);
        strcopy(tag, sizeof(tag), line[eq + 1]);
        TrimString(snd);
        TrimString(tag);
        if (!snd[0]) continue;

        int team;
        if      (StrEqual(tag, "CT",   false)) team = 3;
        else if (StrEqual(tag, "T",    false)) team = 2;
        else                                   team = 0; // BOTH

        if (g_Total >= MAX_SOUNDS)
        {
            LogError("[nga_res] Hit MAX_SOUNDS limit (%d), truncating list", MAX_SOUNDS);
            break;
        }
        strcopy(g_Sound[g_Total], SNDPATH, snd);
        g_Team[g_Total] = team;
        g_Total++;
    }
    delete f;

    LogMessage("[nga_res] Loaded %d sounds from %s", g_Total, path);
}

// ── Load duration lookup table ────────────────────────────────────────────────
// Parses nga_res_delays.cfg (Key = Value format) into the g_mDurations StringMap.
// Format per line:
//   SchuWiClan.de/quake/headshot.mp3 = 1.7
//   // comment
void LoadDurations()
{
    // Recreate the map fresh each load to purge stale entries.
    delete g_mDurations;
    g_mDurations = new StringMap();

    char rel[PLATFORM_MAX_PATH];
    g_cvDelayCfg.GetString(rel, sizeof(rel));

    char path[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, path, sizeof(path), "%s", rel);

    File f = OpenFile(path, "r");
    if (!f)
    {
        LogError("[nga_res] Cannot open delay config: %s", path);
        return;
    }

    int  count = 0;
    char line[SNDPATH + 16];

    while (f.ReadLine(line, sizeof(line)))
    {
        TrimString(line);
        // Skip blank lines and comment lines (// or #)
        if (!line[0] || line[0] == '#') continue;
        if (line[0] == '/' && line[1] == '/') continue;

        // Split on '='
        int eq = FindCharInString(line, '=');
        if (eq < 1) continue;

        line[eq] = '\0';
        char key[SNDPATH];
        char val[16];
        strcopy(key, sizeof(key), line);
        strcopy(val, sizeof(val), line[eq + 1]);
        TrimString(key);
        TrimString(val);
        if (!key[0] || !val[0]) continue;

        float dur = StringToFloat(val);
        if (dur <= 0.0) continue;

        // Store the float as a cell value in the StringMap.
        // Retrieve with: any stored; map.GetValue(key, stored); float f = view_as<float>(stored);
        g_mDurations.SetValue(key, view_as<any>(dur));
        count++;
    }
    delete f;

    LogMessage("[nga_res] Loaded %d sound durations from %s", count, path);
}

// ── Round end event ───────────────────────────────────────────────────────────
public Action OnRoundEnd(Event ev, const char[] name, bool dontBroadcast)
{
    if (!g_cvEnable.BoolValue || g_Total < 1) return Plugin_Continue;

    int winner = ev.GetInt("winner"); // 2=T  3=CT

    if (g_hTimer != null) delete g_hTimer;

    // g_fExtraDelay accumulates all RequestDelay / RequestDelayForSound calls
    // made by other plugins during this round (e.g. LSS on bomb_defused, quake
    // bridge on player_death).  We take the maximum, then reset for next round.
    float totalDelay = g_cvDelay.FloatValue + g_fExtraDelay;
    g_fExtraDelay = 0.0;

    DataPack dp = new DataPack();
    dp.WriteCell(winner);
    g_hTimer = CreateTimer(totalDelay, Timer_Play, dp, TIMER_DATA_HNDL_CLOSE);

    return Plugin_Continue;
}

public Action Timer_Play(Handle tmr, DataPack dp)
{
    g_hTimer = null;
    dp.Reset();
    int winner = dp.ReadCell();

    int idx = NextFromBag(winner);
    if (idx < 0) return Plugin_Stop;

    g_LastPlayed = idx;

    char cmd[SNDPATH + 16];
    Format(cmd, sizeof(cmd), "play %s", g_Sound[idx]);

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i)) continue;
        if (g_bMuted[i]) continue;
        ClientCommand(i, "%s", cmd);
    }

    return Plugin_Stop;
}

// ── Shuffle-bag logic ─────────────────────────────────────────────────────────
int NextFromBag(int winner)
{
    // Rebuild if pool changed (different winning team) or bag is uninitialized
    bool poolChanged = (winner != 0 && winner != g_LastWinner);
    if (g_BagPos >= g_BagSize || poolChanged)
    {
        BuildBag(winner);
        g_LastWinner = winner;
        return g_Bag[g_BagPos++];
    }

    // Same pool, bag exhausted → reshuffle same set without rebuild
    if (g_BagPos >= g_BagSize)
    {
        Shuffle();
        g_BagPos = 0;
    }

    return g_BagSize > 0 ? g_Bag[g_BagPos++] : -1;
}

// Fill bag with all sounds eligible for this winner, then shuffle
void BuildBag(int winner)
{
    g_BagSize = 0;
    for (int i = 0; i < g_Total; i++)
        if (g_Team[i] == 0 || g_Team[i] == winner)
            g_Bag[g_BagSize++] = i;

    Shuffle();
    g_BagPos = 0;
}

// Fisher-Yates in-place shuffle; ensures g_LastPlayed is not at position 0
void Shuffle()
{
    for (int i = g_BagSize - 1; i > 0; i--)
    {
        int j   = GetRandomInt(0, i);
        int tmp = g_Bag[i];
        g_Bag[i] = g_Bag[j];
        g_Bag[j] = tmp;
    }
    // Avoid immediate repeat: if last played sound is at position 0, swap with position 1
    if (g_BagSize > 1 && g_Bag[0] == g_LastPlayed)
    {
        int tmp  = g_Bag[0];
        g_Bag[0] = g_Bag[1];
        g_Bag[1] = tmp;
    }
}
