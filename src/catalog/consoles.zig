const std = @import("std");
const parser = @import("consoles_parser.zig");

const c = @cImport({
    @cInclude("consoles.h");
    @cInclude("handheld_ui.h");
    @cInclude("http_client.h");
    @cInclude("xbox_auth.h");
});

comptime {
    if (@sizeOf(parser.Console) != @sizeOf(c.GoConsole))
        @compileError("console ABI mismatch");
    for (std.meta.fieldNames(parser.Console)) |field|
        if (@offsetOf(parser.Console, field) != @offsetOf(c.GoConsole, field))
            @compileError("console ABI mismatch: " ++ field);
}

fn cString(pointer: [*c]const u8) ?[]const u8 {
    if (pointer == null) return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(pointer)));
}

fn debugEnabled() bool {
    return std.posix.getenv("GREENOVERCAST_DEBUG") != null;
}

fn debug(comptime format: []const u8, args: anytype) void {
    if (debugEnabled()) std.debug.print(format, args);
}

// The library waits for this optional lookup.
const fetch_timeout_seconds: c_long = 5;

fn fetchConsolesJson(
    auth: *c.GoXboxAuth,
    ui: ?*c.GoHandheldUi,
    url_buffer: []u8,
) ?[*c]c.GoHttpResponse {
    const home_token = cString(c.go_xbox_auth_home_gssv_token(auth)) orelse return null;
    const home_base_url = cString(c.go_xbox_auth_home_base_url(auth)) orelse return null;
    const url = std.fmt.bufPrintZ(url_buffer, "{s}/v6/servers/home", .{home_base_url}) catch return null;

    var auth_header_buffer: [16384]u8 = undefined;
    const auth_header = std.fmt.bufPrintZ(
        &auth_header_buffer,
        "Authorization: Bearer {s}",
        .{home_token},
    ) catch return null;

    const stream_width = if (ui) |handle| c.go_handheld_ui_stream_width(handle) else 1280;
    const stream_height = if (ui) |handle| c.go_handheld_ui_stream_height(handle) else 720;
    var device_info_buffer: [1024]u8 = undefined;
    const device_info_header = std.fmt.bufPrintZ(
        &device_info_buffer,
        "X-MS-Device-Info: {{\"appInfo\":{{\"env\":{{\"clientAppId\":\"www.xbox.com\"," ++
            "\"clientAppType\":\"browser\",\"clientAppVersion\":\"26.1.97\"," ++
            "\"clientSdkVersion\":\"10.3.7\",\"httpEnvironment\":\"prod\",\"sdkInstallId\":\"\"}}}}," ++
            "\"dev\":{{\"hw\":{{\"make\":\"Microsoft\",\"model\":\"unknown\",\"sdktype\":\"web\"}}," ++
            "\"os\":{{\"name\":\"android\",\"ver\":\"22631.2715\",\"platform\":\"desktop\"}}," ++
            "\"displayInfo\":{{\"dimensions\":{{\"widthInPixels\":{d},\"heightInPixels\":{d}}}," ++
            "\"pixelDensity\":{{\"dpiX\":1,\"dpiY\":1}}}},\"browser\":{{\"browserName\":\"chrome\"," ++
            "\"browserVersion\":\"140.0.3485.54\"}}}}}}",
        .{ stream_width, stream_height },
    ) catch return null;

    var headers: [3][*c]const u8 = .{
        auth_header.ptr,
        "Accept: application/json",
        device_info_header.ptr,
    };
    return c.go_http_request_with_timeout(
        "GET",
        url.ptr,
        null,
        @ptrCast(&headers),
        headers.len,
        fetch_timeout_seconds,
    );
}

fn fetchConsoles(auth: *c.GoXboxAuth, ui: ?*c.GoHandheldUi, consoles: []parser.Console) !usize {
    var url_buffer: [512]u8 = undefined;
    const response = fetchConsolesJson(auth, ui, &url_buffer) orelse {
        debug("Home streaming unavailable - no console list\n", .{});
        return 0;
    };
    defer c.go_http_response_destroy(response);
    if (c.go_http_response_succeeded(response) == 0) return error.RequestFailed;
    if (response == null or response.*.data == null) return error.InvalidResponse;

    const count = try parser.parseConsoles(response.*.data[0..response.*.len], consoles);
    debug("Consoles found: {d}\n", .{count});
    return count;
}

pub export fn go_consoles_fetch(
    auth: ?*c.GoXboxAuth,
    ui: ?*c.GoHandheldUi,
    out: [*]parser.Console,
    capacity: usize,
) c_int {
    const handle = auth orelse return -1;
    const count = fetchConsoles(handle, ui, out[0..capacity]) catch |err| {
        debug("Console list failed: {s}\n", .{@errorName(err)});
        return -1;
    };
    return @intCast(count);
}
