// Check Wine's TCP table without a Steam account. Build in a scratch directory:
// x86_64-w64-mingw32-gcc probe.c -o steam.exe -lws2_32 -liphlpapi
// Use a test bottle with the engine component: highball run Probe /path/to/steam.exe --verbose
// The name exercises the Steam launch path. Compare cold runs with HB_STEAM_LOOPBACK=0 in
// the bottle's variables and without it. Never put this probe in an actual Steam installation.
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <stdio.h>
#include <stdlib.h>

// Steam checks that the outgoing end of the connection belongs to its helper.
// Look up that end by this process and the listener's address and port.
static int table_port(const struct sockaddr_in *listener)
{
    DWORD size = 0;
    if (GetExtendedTcpTable(NULL, &size, FALSE, AF_INET, TCP_TABLE_OWNER_PID_ALL, 0)
        != ERROR_INSUFFICIENT_BUFFER) return -1;
    MIB_TCPTABLE_OWNER_PID *table = malloc(size);
    if (!table) return -1;
    int port = -1;
    if (GetExtendedTcpTable(table, &size, FALSE, AF_INET, TCP_TABLE_OWNER_PID_ALL, 0) == NO_ERROR) {
        for (DWORD i = 0; i < table->dwNumEntries; ++i) {
            MIB_TCPROW_OWNER_PID *row = &table->table[i];
            if (row->dwOwningPid == GetCurrentProcessId() && row->dwState == MIB_TCP_STATE_ESTAB &&
                row->dwRemoteAddr == listener->sin_addr.s_addr && row->dwRemotePort == listener->sin_port) {
                port = ntohs((u_short)row->dwLocalPort);
                break;
            }
        }
    }
    free(table);
    return port;
}

int main(void)
{
    WSADATA data;
    if (WSAStartup(MAKEWORD(2, 2), &data)) return 2;
    SOCKET server = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in listener = {0};
    listener.sin_family = AF_INET;
    listener.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int size = sizeof(listener);
    if (bind(server, (struct sockaddr *)&listener, size) || listen(server, 1) ||
        getsockname(server, (struct sockaddr *)&listener, &size)) return 2;

    int matched = 0;
    for (int i = 0; i < 20; ++i) {
        SOCKET client = socket(AF_INET, SOCK_STREAM, 0);
        u_long nonblocking = 1;
        if (ioctlsocket(client, FIONBIO, &nonblocking)) return 2;
        if (connect(client, (struct sockaddr *)&listener, sizeof(listener)) &&
            WSAGetLastError() != WSAEWOULDBLOCK) return 2;
        struct sockaddr_in peer;
        size = sizeof(peer);
        SOCKET accepted = accept(server, (struct sockaddr *)&peer, &size);
        if (accepted == INVALID_SOCKET || !peer.sin_port) return 2;
        int port = table_port(&listener);
        if (port == ntohs(peer.sin_port)) ++matched;
        else printf("peer port %u, TCP table %d\n", ntohs(peer.sin_port), port);
        closesocket(accepted);
        closesocket(client);
    }
    printf("%d/20 TCP table ports match the peer\n", matched);
    closesocket(server);
    WSACleanup();
    return matched == 20 ? 0 : 1;
}
