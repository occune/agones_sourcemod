#include <sourcemod>
#include <ripext>

HTTPClient g_httpClient;
JSONObject g_emptyBody;

bool g_bReadyConfirmed = false;
bool g_bAllocated = false;
bool g_bHadPlayers = false;
Handle g_hEmptyShutdownTimer = null;

ConVar g_cvSdkPort;
ConVar g_cvEmptyShutdownDelay;

public Plugin myinfo =
{
    name = "Agones Ephemeral SDK",
    author = "Adaptive Collaborator",
    description = "Manages Ready, Health, Allocate, and Shutdown via Agones REST API",
    version = "2.1"
};

public void OnPluginStart()
{
    g_cvSdkPort = CreateConVar(
        "agones_sdk_http_port",
        "9358",
        "Agones SDK sidecar HTTP port",
        FCVAR_NONE,
        true, 1.0,
        true, 65535.0
    );

    g_cvEmptyShutdownDelay = CreateConVar(
        "agones_empty_shutdown_delay",
        "120.0",
        "Seconds after the last human disconnects before calling Shutdown()",
        FCVAR_NONE,
        true, 10.0
    );

    g_cvSdkPort.AddChangeHook(OnSdkPortChanged);

    g_emptyBody = new JSONObject();
    RebuildHttpClient();

    // Hook match-end events for L4D2 and TF2 to trigger clean ephemeral recycle
    HookEventEx("finale_win", Event_MatchEnd, EventHookMode_PostNoCopy);
    HookEventEx("mvm_mission_complete", Event_MatchEnd, EventHookMode_PostNoCopy);
    HookEventEx("tf_game_over", Event_MatchEnd, EventHookMode_PostNoCopy);

    // Health heartbeat survives map changes
    CreateTimer(2.0, Timer_SendHealth, _, TIMER_REPEAT);
}

void RebuildHttpClient()
{
    delete g_httpClient;

    char port[16];
    g_cvSdkPort.GetString(port, sizeof(port));

    char baseUrl[64];
    Format(baseUrl, sizeof(baseUrl), "http://127.0.0.1:%s", port);
    g_httpClient = new HTTPClient(baseUrl);
}

public void OnSdkPortChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
    RebuildHttpClient();
}

public void OnMapStart()
{
    // Trigger Ready once the first map is loaded; retry until 200 OK
    if (!g_bReadyConfirmed)
    {
        CreateTimer(2.0, Timer_EnsureReady, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
    }
}

public Action Timer_EnsureReady(Handle timer)
{
    if (g_bReadyConfirmed)
    {
        return Plugin_Stop;
    }

    PrintToServer("[AGONES] Sending Ready()");
    g_httpClient.Post("ready", g_emptyBody, OnReadyResponse);
    return Plugin_Continue;
}

public void OnReadyResponse(HTTPResponse response, any value)
{
    if (response.Status == HTTPStatus_OK)
    {
        g_bReadyConfirmed = true;
        PrintToServer("[AGONES] GameServer is now Ready");
    }
    else
    {
        PrintToServer("[AGONES] Ready() failed (status %d), will retry...", response.Status);
    }
}

public Action Timer_SendHealth(Handle timer)
{
    g_httpClient.Post("health", g_emptyBody, OnHealthResponse);
    return Plugin_Continue;
}

public void OnHealthResponse(HTTPResponse response, any value)
{
    if (response.Status != HTTPStatus_OK)
    {
        PrintToServer("[AGONES] Health() failed with status: %d", response.Status);
    }
}

public void OnClientPostAdminCheck(int client)
{
    if (IsFakeClient(client))
    {
        return;
    }

    g_bHadPlayers = true;

    // Cancel pending empty-server shutdown if someone rejoined
    if (g_hEmptyShutdownTimer != null)
    {
        delete g_hEmptyShutdownTimer;
        g_hEmptyShutdownTimer = null;
    }

    // Self-allocate on first human join so FleetAutoscaler replenishes the buffer
    if (!g_bAllocated && g_bReadyConfirmed)
    {
        g_bAllocated = true;
        PrintToServer("[AGONES] First player joined — sending Allocate()");
        g_httpClient.Post("allocate", g_emptyBody, OnGenericResponse);
    }
}

public void OnClientDisconnect_Post(int client)
{
    if (!g_bHadPlayers || GetHumanCount() > 0)
    {
        return;
    }

    if (g_hEmptyShutdownTimer == null)
    {
        float delay = g_cvEmptyShutdownDelay.FloatValue;
        PrintToServer("[AGONES] Server empty — scheduling Shutdown() in %.0fs", delay);
        g_hEmptyShutdownTimer = CreateTimer(delay, Timer_ShutdownServer);
    }
}

public void Event_MatchEnd(Event event, const char[] name, bool dontBroadcast)
{
    PrintToServer("[AGONES] Match ended (%s) — shutting down in 15s", name);
    CreateTimer(15.0, Timer_ShutdownServer);
}

public Action Timer_ShutdownServer(Handle timer)
{
    g_hEmptyShutdownTimer = null;
    PrintToServer("[AGONES] Sending Shutdown()");
    g_httpClient.Post("shutdown", g_emptyBody, OnGenericResponse);
    return Plugin_Stop;
}

public void OnGenericResponse(HTTPResponse response, any value)
{
    if (response.Status != HTTPStatus_OK)
    {
        PrintToServer("[AGONES] SDK call failed with status: %d", response.Status);
    }
}

int GetHumanCount()
{
    int count = 0;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && !IsFakeClient(i))
        {
            count++;
        }
    }
    return count;
}

public void OnPluginEnd()
{
    delete g_httpClient;
    delete g_emptyBody;
}
