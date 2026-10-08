const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;

pub const rl = @cImport({
    @cInclude("raylib.h");
    @cInclude("rlgl.h");
});

pub const net = @cImport({
    if (is_windows) {
        @cDefine("_FORTIFY_SOURCE", "0");
        @cInclude("winsock2.h");
        @cInclude("ws2tcpip.h");
    } else {
        @cInclude("sys/socket.h");
        @cInclude("netinet/in.h");
        @cInclude("arpa/inet.h");
        @cInclude("unistd.h");
        @cInclude("netdb.h");
    }
});
