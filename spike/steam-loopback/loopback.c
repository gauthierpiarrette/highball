// WineHQ #60704, highball#953. On macOS 27.3 a nonblocking connect can return
// EINPROGRESS while getsockname still reports port zero. Wine 10 caches that
// port in its TCP table, so Steam cannot identify its own browser connection.
// Let the kernel pick the port before connect, only on an unbound loopback stream.
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>

static void bind_loopback(int fd)
{
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || !(flags & O_NONBLOCK)) return;

    int type;
    socklen_t size = sizeof(type);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) || type != SOCK_STREAM) return;

    struct sockaddr_in local = {0};
    size = sizeof(local);
    if (getsockname(fd, (struct sockaddr *)&local, &size) ||
        local.sin_family != AF_INET || local.sin_port != 0 ||
        local.sin_addr.s_addr != htonl(INADDR_ANY)) return;

    local.sin_len = sizeof(local);
    local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    (void)bind(fd, (const struct sockaddr *)&local, sizeof(local));
}

static int loopback_connect(int fd, const struct sockaddr *dest, socklen_t len)
{
    if (dest && len >= sizeof(struct sockaddr_in) && dest->sa_family == AF_INET &&
        ((const struct sockaddr_in *)dest)->sin_addr.s_addr == htonl(INADDR_LOOPBACK)) {
        int saved = errno;
        bind_loopback(fd);
        errno = saved;
    }
    return connect(fd, dest, len);
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *replacee; } interposer =
    { (const void *)loopback_connect, (const void *)connect };
