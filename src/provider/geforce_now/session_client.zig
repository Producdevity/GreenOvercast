const std = @import("std");
const auth_client = @import("auth_client.zig");
const protocol = @import("cloudmatch_protocol.zig");
const subscription = @import("subscription_protocol.zig");
const uuid = @import("uuid");
const ads = @import("ad_protocol.zig");

pub const StreamPreferences = @import("stream_preferences.zig").Preferences;

pub const AdHandler = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, *Client, ads.Opportunity, u8) anyerror!void,
};

const c = @cImport({
    @cInclude("handheld_ui.h");
    @cInclude("http_client.h");
});

const maximum_create_attempts = 6;
const client_version = "2.0.80.173";
const user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " ++
    "(KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36 NVIDIACEFClient/HEAD/debb5919f6 " ++
    "GFN-PC/" ++ client_version;

const fallback_stream_width: u16 = 1024;
const fallback_stream_height: u16 = 768;
const maximum_stream_width: u16 = 1280;
const maximum_stream_height: u16 = 768;
const maximum_bearer_length = 64 * 1024;

pub const Client = struct {
    allocator: std.mem.Allocator,
    auth: *auth_client.Client,
    ui: *c.GoHandheldUi,
    client_id: [uuid.string_length + 1]u8,
    session: ?protocol.Session = null,
    streaming_url: ?[]u8 = null,
    last_http_status: c_long = 0,
    last_response_retryable: ?bool = null,
    stream_width: u16 = fallback_stream_width,
    stream_height: u16 = fallback_stream_height,
    stream_preferences: StreamPreferences = .{},
    stream_frames_per_second: u16 = (StreamPreferences{}).frames_per_second,
    ad_handler: ?AdHandler = null,
    ad_stop: ?*std.atomic.Value(bool) = null,
    completed_ads: std.ArrayListUnmanaged([]u8) = .{},
    app_id: ?[]u8 = null,

    pub fn create(
        allocator: std.mem.Allocator,
        auth: *auth_client.Client,
        ui_pointer: *anyopaque,
    ) !*Client {
        const client = try allocator.create(Client);
        client.* = .{
            .allocator = allocator,
            .auth = auth,
            .ui = @ptrCast(ui_pointer),
            .client_id = undefined,
        };
        uuid.generate(&client.client_id);
        return client;
    }

    pub fn destroy(self: *Client) void {
        if (self.app_id) |id| self.allocator.free(id);
        self.clearAds();
        if (self.session) |*session| session.deinit();
        if (self.streaming_url) |url| self.allocator.free(url);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn start(
        self: *Client,
        app_id: []const u8,
        internal_title: []const u8,
        width: u16,
        height: u16,
        preferences: StreamPreferences,
    ) !void {
        if (self.session != null) return error.SessionAlreadyActive;
        try preferences.validate();
        self.stream_preferences = preferences;
        self.clearAds();
        uuid.generate(&self.client_id);
        if (self.app_id) |id| self.allocator.free(id);
        self.app_id = null;
        self.app_id = try self.allocator.dupe(u8, app_id);
        const bearer = self.auth.bearer() orelse return error.MissingCredentials;
        const provider_url = self.auth.streamingUrl() orelse return error.MissingProvider;
        const user_age = try self.auth.fetchUserAge();
        try self.selectStreamMode(provider_url, bearer, width, height);
        if (self.streaming_url) |url| self.allocator.free(url);
        self.streaming_url = null;
        self.streaming_url = self.resolveStreamingUrl(provider_url, bearer) catch |err| fallback: {
            if (err == error.Cancelled) return err;
            std.debug.print("GeForce NOW region discovery failed: {s}\n", .{@errorName(err)});
            break :fallback try self.allocator.dupe(u8, provider_url);
        };
        const local_url = self.streaming_url.?;
        if (!std.mem.eql(u8, local_url, provider_url))
            std.debug.print("GeForce NOW local streaming region selected\n", .{});

        const body = try protocol.buildSessionRequest(
            self.allocator,
            app_id,
            internal_title,
            self.auth.stableDeviceId(),
            self.stream_width,
            self.stream_height,
            self.stream_frames_per_second,
            user_age,
        );
        defer self.allocator.free(body);
        self.session = self.createSessionWithRetry(local_url, body, bearer) catch |err| retry: {
            if (err == error.Cancelled) return err;
            if (std.mem.eql(u8, local_url, provider_url) or
                !retryableRequestFailure(
                    err,
                    self.last_http_status,
                    self.last_response_retryable,
                ))
            {
                self.logActiveSessions(provider_url, bearer, app_id);
                return err;
            }
            std.debug.print("GeForce NOW local region rejected the session; retrying provider endpoint\n", .{});
            const fallback_url = try self.allocator.dupe(u8, provider_url);
            self.allocator.free(self.streaming_url.?);
            self.streaming_url = fallback_url;
            break :retry self.createSession(provider_url, body, bearer) catch |provider_error| {
                self.logActiveSessions(provider_url, bearer, app_id);
                return provider_error;
            };
        };
    }

    pub fn waitUntilReady(self: *Client) !void {
        var consecutive_server_errors: usize = 0;
        while (true) {
            const current = if (self.session) |*session| session else return error.MissingSession;
            if (current.ended()) return error.SessionEnded;
            if (current.ads) |admission| {
                if (admission.required) for (admission.opportunities) |opportunity| {
                    var handled = false;
                    for (self.completed_ads.items) |id| if (std.mem.eql(u8, id, opportunity.id)) {
                        handled = true;
                        break;
                    };
                    if (handled) continue;
                    if (self.completed_ads.items.len == 64) return error.TooManyAdOpportunities;
                    const handler = self.ad_handler orelse return error.AdPlayerUnavailable;
                    const id = try self.allocator.dupe(u8, opportunity.id);
                    errdefer self.allocator.free(id);
                    try handler.run(handler.context, self, opportunity, admission.provider);
                    try self.completed_ads.append(self.allocator, id);
                };
                if (current.ready() and current.signaling_url != null and !admission.required) return;
            } else if (current.ready() and current.signaling_url != null) return;
            self.drawProgress(current);
            if (c.go_handheld_ui_wait(self.ui, pollDelay(consecutive_server_errors)) != 0)
                return error.Cancelled;

            const bearer = self.auth.bearer() orelse return error.MissingCredentials;
            const base = self.streaming_url orelse return error.MissingProvider;
            var url_buffer: [768]u8 = undefined;
            const url = try std.fmt.bufPrintZ(
                &url_buffer,
                "{s}v2/session/{s}",
                .{ base, current.id },
            );
            const response = self.request("GET", url, null, bearer) catch |err| {
                if (!retryableRequestFailure(err, self.last_http_status, self.last_response_retryable))
                    return err;
                consecutive_server_errors += 1;
                if (consecutive_server_errors > 12) return error.SessionPollFailed;
                continue;
            };
            defer c.go_http_response_destroy(response);
            consecutive_server_errors = 0;
            var next = try protocol.parseSession(
                self.allocator,
                response.*.data[0..response.*.len],
            );
            if (!std.mem.eql(u8, next.id, current.id)) {
                next.deinit();
                return error.SessionIdentityChanged;
            }
            next.retainRouting(current);
            current.deinit();
            self.session = next;
        }
    }

    pub fn stop(self: *Client) !void {
        const session = if (self.session) |*value| value else return;
        defer {
            session.deinit();
            self.session = null;
        }
        const bearer = self.auth.bearer() orelse return error.MissingCredentials;
        const base = self.streaming_url orelse return error.MissingProvider;
        var url_buffer: [768]u8 = undefined;
        const url = try std.fmt.bufPrintZ(
            &url_buffer,
            "{s}v2/session/{s}",
            .{ base, session.id },
        );
        const response = try self.request("DELETE", url, null, bearer);
        c.go_http_response_destroy(response);
    }

    fn clearAds(self: *Client) void {
        for (self.completed_ads.items) |id| self.allocator.free(id);
        self.completed_ads.deinit(self.allocator);
        self.completed_ads = .{};
    }

    pub fn reportAd(self: *Client, id: []const u8, update: ads.Update) !void {
        const session = self.session orelse return error.MissingSession;
        const admission = session.ads orelse return error.MissingAdMetadata;
        const base = admission.control_base orelse self.streaming_url orelse return error.MissingProvider;
        const bearer = self.auth.bearer() orelse return error.MissingCredentials;
        const body = try ads.buildUpdate(self.allocator, id, update, std.time.timestamp());
        defer self.allocator.free(body);
        var buffer: [1024]u8 = undefined;
        const url = try std.fmt.bufPrintZ(&buffer, "{s}v2/session/{s}", .{ base, session.id });
        const response = try self.request("PUT", url, body, bearer);
        defer c.go_http_response_destroy(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.*.data[0..response.*.len], .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.AdUpdateRejected;
        const status = parsed.value.object.get("requestStatus") orelse return error.AdUpdateRejected;
        if (status != .object) return error.AdUpdateRejected;
        const code = status.object.get("statusCode") orelse return error.AdUpdateRejected;
        if (code != .integer or code.integer != 1) return error.AdUpdateRejected;
    }

    pub fn sessionInfo(self: *Client) ?*const protocol.Session {
        return if (self.session) |*session| session else null;
    }

    pub fn clientId(self: *const Client) []const u8 {
        return std.mem.sliceTo(&self.client_id, 0);
    }

    pub fn streamWidth(self: *const Client) u16 {
        return self.stream_width;
    }

    pub fn streamHeight(self: *const Client) u16 {
        return self.stream_height;
    }

    pub fn streamFramesPerSecond(self: *const Client) u16 {
        return self.stream_frames_per_second;
    }

    fn request(
        self: *Client,
        method: [*:0]const u8,
        url: [:0]const u8,
        body: ?[]const u8,
        bearer: []const u8,
    ) ![*c]c.GoHttpResponse {
        const terminated_body = if (body) |value| try self.allocator.dupeZ(u8, value) else null;
        defer if (terminated_body) |value| self.allocator.free(value);
        const authorization = try authorizationHeader(self.allocator, bearer);
        defer secureFree(self.allocator, authorization);
        var dynamic_headers: [2][256]u8 = undefined;
        var headers = [_][*c]const u8{
            authorization.ptr,
            try header(&dynamic_headers[0], "nv-client-id", null, self.auth.protocolClientId()),
            try header(&dynamic_headers[1], "x-device-id", null, self.auth.stableDeviceId()),
            "Accept: application/json",
            "Content-Type: application/json",
            "Connection: close",
            "Origin: https://play.geforcenow.com",
            "Referer: https://play.geforcenow.com/",
            "nv-browser-type: CHROME",
            "nv-client-streamer: WEBRTC",
            "nv-client-type: BROWSER",
            "nv-client-version: 30.0",
            "nv-device-make: UNKNOWN",
            "nv-device-model: UNKNOWN",
            "nv-device-os: WINDOWS",
            "nv-device-type: DESKTOP",
            "User-Agent: " ++ user_agent,
        };
        self.last_http_status = 0;
        self.last_response_retryable = null;
        // Session deletion must finish after a local stop request.
        const cancelable = !std.mem.eql(u8, std.mem.span(method), "DELETE");
        const response = c.go_http_request_bounded_cancelable(
            method,
            url.ptr,
            if (terminated_body) |value| value.ptr else null,
            @ptrCast(&headers),
            headers.len,
            8 * 1024 * 1024,
            if (cancelable) requestCancelled else null,
            self,
        );
        if (response == null) {
            if (cancelable and c.go_handheld_ui_cancelled(self.ui) != 0) return error.Cancelled;
            return error.HttpRequestFailed;
        }
        self.last_http_status = response.*.status;
        if (response.*.status < 200 or response.*.status >= 300 or
            (cancelable and response.*.data == null))
        {
            const status = response.*.status;
            std.debug.print("GeForce NOW session request failed: HTTP {d}\n", .{status});
            if (response.*.data != null) {
                self.last_response_retryable = protocol.sessionFailureIsRetryable(
                    self.allocator,
                    response.*.data[0..response.*.len],
                );
                var summary_buffer: [384]u8 = undefined;
                if (protocol.writeErrorSummary(
                    self.allocator,
                    response.*.data[0..response.*.len],
                    &summary_buffer,
                )) |summary| std.debug.print("GeForce NOW session error: {s}\n", .{summary});
            }
            c.go_http_response_destroy(response);
            return error.HttpRequestRejected;
        }
        return response;
    }

    fn createSession(
        self: *Client,
        base: []const u8,
        body: []const u8,
        bearer: []const u8,
    ) !protocol.Session {
        var url_buffer: [768]u8 = undefined;
        const url = try buildCreateSessionUrl(&url_buffer, base);
        const response = try self.request("POST", url, body, bearer);
        defer c.go_http_response_destroy(response);
        return protocol.parseSession(
            self.allocator,
            response.*.data[0..response.*.len],
        );
    }

    fn createSessionWithRetry(
        self: *Client,
        base: []const u8,
        body: []const u8,
        bearer: []const u8,
    ) !protocol.Session {
        var attempt: usize = 0;
        while (attempt < maximum_create_attempts) : (attempt += 1) {
            if (self.createSession(base, body, bearer)) |session| {
                return session;
            } else |err| {
                if (err == error.Cancelled or
                    attempt + 1 >= maximum_create_attempts or
                    !retryableRequestFailure(
                        err,
                        self.last_http_status,
                        self.last_response_retryable,
                    ))
                    return err;

                const delay = createRetryDelay(attempt);
                std.debug.print(
                    "GeForce NOW session creation retry {d}/{d} in {d} seconds\n",
                    .{ attempt + 2, maximum_create_attempts, delay / 1000 },
                );
                c.go_handheld_ui_draw_loading(
                    self.ui,
                    "NVIDIA SERVER BUSY",
                    "RETRYING SESSION REQUEST",
                    c.GO_HANDHELD_UI_ACTION_CANCEL,
                );
                if (c.go_handheld_ui_wait(self.ui, delay) != 0)
                    return error.Cancelled;
            }
        }
        unreachable;
    }

    fn logActiveSessions(
        self: *Client,
        base: []const u8,
        bearer: []const u8,
        app_id: []const u8,
    ) void {
        var url_buffer: [768]u8 = undefined;
        const url = std.fmt.bufPrintZ(&url_buffer, "{s}v2/session", .{base}) catch return;
        const response = self.request("GET", url, null, bearer) catch return;
        defer c.go_http_response_destroy(response);
        const summary = protocol.parseActiveSessionSummary(
            self.allocator,
            response.*.data[0..response.*.len],
            self.auth.stableDeviceId(),
            app_id,
        ) catch return;
        std.debug.print(
            "GeForce NOW active sessions: {d} total, {d} from this device, {d} for this game\n",
            .{ summary.active, summary.same_device, summary.matching_app },
        );
    }

    fn selectStreamMode(
        self: *Client,
        provider_url: []const u8,
        bearer: []const u8,
        display_width: u16,
        display_height: u16,
    ) !void {
        self.stream_width = fallback_stream_width;
        self.stream_height = fallback_stream_height;
        self.stream_frames_per_second = self.stream_preferences.frames_per_second;
        const summary = self.fetchSubscriptionStatus(provider_url, bearer) catch |err| {
            if (err == error.Cancelled) return err;
            std.debug.print("GeForce NOW membership check unavailable: {s}\n", .{@errorName(err)});
            return;
        };
        std.debug.print(
            "GeForce NOW membership: {s}, state: {s}, gameplay allowed: {s}, entitled resolutions: {d}\n",
            .{
                summary.tier(),
                summary.state(),
                if (summary.gameplay_allowed) |allowed|
                    if (allowed) "yes" else "no"
                else
                    "unknown",
                summary.entitled_resolutions,
            },
        );
        if (summary.bestForDisplayWithin(
            display_width,
            display_height,
            self.stream_preferences.frames_per_second,
            maximum_stream_width,
            maximum_stream_height,
        )) |selected| {
            self.stream_width = selected.width;
            self.stream_height = selected.height;
            self.stream_frames_per_second = selected.frames_per_second;
            std.debug.print(
                "GeForce NOW stream mode: {d}x{d}@{d} for {d}x{d} display, max bitrate {d} kbps\n",
                .{
                    selected.width,
                    selected.height,
                    selected.frames_per_second,
                    display_width,
                    display_height,
                    self.stream_preferences.max_bitrate_kbps,
                },
            );
        }
    }

    fn fetchSubscriptionStatus(
        self: *Client,
        provider_url: []const u8,
        bearer: []const u8,
    ) !subscription.Summary {
        const user_id = try self.auth.userId(self.allocator);
        defer self.allocator.free(user_id);
        if (!validQueryValue(user_id)) return error.InvalidUserId;

        var server_info_url_buffer: [768]u8 = undefined;
        const server_info_url = try std.fmt.bufPrintZ(
            &server_info_url_buffer,
            "{s}v2/serverInfo",
            .{provider_url},
        );
        const server_info_response = try self.request("GET", server_info_url, null, bearer);
        defer c.go_http_response_destroy(server_info_response);
        const vpc_id = try protocol.parseVpcId(
            self.allocator,
            server_info_response.*.data[0..server_info_response.*.len],
        );
        defer self.allocator.free(vpc_id);
        if (!validQueryValue(vpc_id)) return error.InvalidVpcId;

        var url_buffer: [1024]u8 = undefined;
        const url = try std.fmt.bufPrintZ(
            &url_buffer,
            "https://mes.geforcenow.com/v4/subscriptions?serviceName=gfn_pc&languageCode=en_US&vpcId={s}&userId={s}",
            .{ vpc_id, user_id },
        );
        const authorization = try authorizationHeader(self.allocator, bearer);
        defer secureFree(self.allocator, authorization);
        var client_id_buffer: [256]u8 = undefined;
        var headers = [_][*c]const u8{
            authorization.ptr,
            try header(&client_id_buffer, "nv-client-id", null, self.auth.protocolClientId()),
            "Accept: application/json",
            "nv-client-streamer: NVIDIA-CLASSIC",
            "nv-client-type: NATIVE",
            "nv-client-version: " ++ client_version,
            "nv-device-os: LINUX",
            "nv-device-type: DESKTOP",
            "User-Agent: " ++ user_agent,
        };
        const response = c.go_http_request_bounded_cancelable(
            "GET",
            url.ptr,
            null,
            @ptrCast(&headers),
            headers.len,
            1024 * 1024,
            requestCancelled,
            self,
        );
        defer c.go_http_response_destroy(response);
        if (response == null and c.go_handheld_ui_cancelled(self.ui) != 0)
            return error.Cancelled;
        if (response == null or response.*.status < 200 or response.*.status >= 300 or
            response.*.data == null)
        {
            const status = if (response) |value| value.*.status else 0;
            std.debug.print("GeForce NOW membership check failed: HTTP {d}\n", .{status});
            return error.SubscriptionRequestFailed;
        }
        return subscription.parse(
            self.allocator,
            response.*.data[0..response.*.len],
        );
    }

    fn resolveStreamingUrl(
        self: *Client,
        provider_url: []const u8,
        bearer: []const u8,
    ) ![]u8 {
        var url_buffer: [768]u8 = undefined;
        const url = try std.fmt.bufPrintZ(&url_buffer, "{s}v2/serverInfo", .{provider_url});
        const authorization = try authorizationHeader(self.allocator, bearer);
        defer secureFree(self.allocator, authorization);
        var dynamic_headers: [2][256]u8 = undefined;
        var headers = [_][*c]const u8{
            authorization.ptr,
            try header(&dynamic_headers[0], "nv-client-id", null, self.auth.protocolClientId()),
            try header(&dynamic_headers[1], "x-device-id", null, self.auth.stableDeviceId()),
            "Accept: application/json",
            "nv-client-streamer: WEBRTC",
            "nv-client-type: BROWSER",
            "nv-client-version: " ++ client_version,
            "nv-device-os: LINUX",
            "nv-device-type: DESKTOP",
            "User-Agent: " ++ user_agent,
        };
        const response = c.go_http_request_bounded_cancelable(
            "GET",
            url.ptr,
            null,
            @ptrCast(&headers),
            headers.len,
            1024 * 1024,
            requestCancelled,
            self,
        );
        defer c.go_http_response_destroy(response);
        if (response == null and c.go_handheld_ui_cancelled(self.ui) != 0)
            return error.Cancelled;
        if (response == null or response.*.status < 200 or response.*.status >= 300 or
            response.*.data == null)
            return error.ServerInfoRequestFailed;
        return (try protocol.parseLocalRegionUrl(
            self.allocator,
            response.*.data[0..response.*.len],
        )) orelse self.allocator.dupe(u8, provider_url);
    }

    fn drawProgress(self: *Client, session: *const protocol.Session) void {
        var detail_buffer: [96]u8 = undefined;
        const detail = if (session.queue_position) |position|
            std.fmt.bufPrintZ(&detail_buffer, "QUEUE POSITION {d}", .{position}) catch return
        else switch (session.setup_step orelse 0) {
            1 => std.fmt.bufPrintZ(&detail_buffer, "WAITING FOR A STREAMING RIG", .{}) catch return,
            5 => std.fmt.bufPrintZ(&detail_buffer, "CLOSING THE PREVIOUS SESSION", .{}) catch return,
            6 => std.fmt.bufPrintZ(&detail_buffer, "PREPARING GAME STORAGE", .{}) catch return,
            else => std.fmt.bufPrintZ(&detail_buffer, "PREPARING THE GAME", .{}) catch return,
        };
        c.go_handheld_ui_draw_loading(
            self.ui,
            "STARTING GEFORCE NOW",
            detail.ptr,
            c.GO_HANDHELD_UI_ACTION_CANCEL,
        );
    }
};

fn requestCancelled(context: ?*anyopaque) callconv(.c) c_int {
    const client: *Client = @ptrCast(@alignCast(context orelse return 1));
    if (client.ad_stop) |stop| return @intFromBool(stop.load(.acquire));
    return c.go_handheld_ui_cancel_requested(client.ui);
}

fn retryableRequestFailure(err: anyerror, status: c_long, service_retryable: ?bool) bool {
    if (err == error.HttpRequestFailed) return true;
    if (err != error.HttpRequestRejected) return false;
    if (service_retryable) |retryable| return retryable;
    return switch (status) {
        408, 425, 429, 500, 502, 503, 504 => true,
        else => false,
    };
}

fn createRetryDelay(attempt: usize) c_uint {
    return switch (attempt) {
        0 => 4000,
        1 => 8000,
        else => 16000,
    };
}

fn pollDelay(consecutive_errors: usize) c_uint {
    if (consecutive_errors == 0) return 2000;
    const shift: u4 = @intCast(@min(consecutive_errors - 1, 3));
    return @min(@as(c_uint, 2000) << shift, 15000);
}

fn buildCreateSessionUrl(output: []u8, streaming_url: []const u8) ![:0]u8 {
    return std.fmt.bufPrintZ(
        output,
        "{s}v2/session?keyboardLayout=en-US_qwerty&languageCode=en_US",
        .{streaming_url},
    );
}

fn header(
    output: []u8,
    name: []const u8,
    scheme: ?[]const u8,
    value: []const u8,
) ![*c]const u8 {
    const result = if (scheme) |prefix|
        try std.fmt.bufPrintZ(output, "{s}: {s} {s}", .{ name, prefix, value })
    else
        try std.fmt.bufPrintZ(output, "{s}: {s}", .{ name, value });
    return result.ptr;
}

fn authorizationHeader(allocator: std.mem.Allocator, bearer: []const u8) ![:0]u8 {
    if (bearer.len == 0 or bearer.len > maximum_bearer_length)
        return error.InvalidBearerToken;
    return std.fmt.allocPrintZ(allocator, "Authorization: GFNJWT {s}", .{bearer});
}

fn secureFree(allocator: std.mem.Allocator, value: [:0]u8) void {
    std.crypto.secureZero(u8, value);
    allocator.free(value);
}

fn validQueryValue(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.')
            return false;
    }
    return true;
}

test "session polling backs off after server failures" {
    try std.testing.expectEqual(@as(c_uint, 2000), pollDelay(0));
    try std.testing.expectEqual(@as(c_uint, 2000), pollDelay(1));
    try std.testing.expectEqual(@as(c_uint, 4000), pollDelay(2));
    try std.testing.expectEqual(@as(c_uint, 15000), pollDelay(9));
}

test "session requests retry only temporary transport and server failures" {
    try std.testing.expect(retryableRequestFailure(error.HttpRequestFailed, 0, null));
    try std.testing.expect(retryableRequestFailure(error.HttpRequestRejected, 429, null));
    try std.testing.expect(retryableRequestFailure(error.HttpRequestRejected, 500, true));
    try std.testing.expect(!retryableRequestFailure(error.HttpRequestRejected, 500, false));
    try std.testing.expect(!retryableRequestFailure(error.HttpRequestRejected, 401, null));
    try std.testing.expect(!retryableRequestFailure(error.RequestRejected, 200, null));
    try std.testing.expect(!retryableRequestFailure(error.Cancelled, 0, null));
}

test "session creation retry delay is bounded" {
    try std.testing.expectEqual(@as(c_uint, 4000), createRetryDelay(0));
    try std.testing.expectEqual(@as(c_uint, 8000), createRetryDelay(1));
    try std.testing.expectEqual(@as(c_uint, 16000), createRetryDelay(2));
    try std.testing.expectEqual(@as(c_uint, 16000), createRetryDelay(9));
}

test "session creation uses the resolved streaming endpoint" {
    var output: [256]u8 = undefined;
    const url = try buildCreateSessionUrl(
        &output,
        "https://np-ams-01.cloudmatchbeta.nvidiagrid.net/",
    );
    try std.testing.expectEqualStrings(
        "https://np-ams-01.cloudmatchbeta.nvidiagrid.net/v2/session?keyboardLayout=en-US_qwerty&languageCode=en_US",
        url,
    );
}

test "accepts only query-safe service identifiers" {
    try std.testing.expect(validQueryValue("NP-AMS-08"));
    try std.testing.expect(validQueryValue("12345678-1234-4abc-8def-123456789abc"));
    try std.testing.expect(!validQueryValue("value&other=1"));
}

test "authorization header accepts realistic token lengths" {
    const bearer = try std.testing.allocator.alloc(u8, 16 * 1024);
    defer std.testing.allocator.free(bearer);
    @memset(bearer, 'a');
    const value = try authorizationHeader(std.testing.allocator, bearer);
    defer secureFree(std.testing.allocator, value);
    try std.testing.expect(std.mem.endsWith(u8, value, bearer));
}

test "session allocation and region discovery identify the WebRTC client" {
    const http = @import("gfn_http_fake");
    http.reset();
    defer http.reset();
    http.cancel_on_poll = std.math.maxInt(usize);
    var auth = http.authClient(auth_client.Client);
    var client = Client{
        .allocator = std.testing.allocator,
        .auth = &auth,
        .ui = @ptrCast(auth.ui),
        .client_id = [_]u8{0} ** 37,
    };
    http.replyJson("{}");
    const response = try client.request("POST", "https://example.invalid/v2/session", "{}", "test-bearer");
    c.go_http_response_destroy(response);
    try std.testing.expect(http.last_browser_client and http.last_webrtc_streamer);

    http.replyJson(
        \\{"metaData":[]}
    );
    const region = try client.resolveStreamingUrl("https://example.invalid/", "test-bearer");
    defer std.testing.allocator.free(region);
    try std.testing.expect(http.last_browser_client and http.last_webrtc_streamer);
}

test "queue polling preserves cancellation without retrying the request" {
    const http = @import("gfn_http_fake");
    http.reset();
    var auth = http.authClient(auth_client.Client);
    var client = Client{
        .allocator = std.testing.allocator,
        .auth = &auth,
        .ui = @ptrCast(auth.ui),
        .client_id = [_]u8{0} ** 37,
        .streaming_url = @constCast("https://example.invalid/"),
        .session = try protocol.parseSession(std.testing.allocator,
            \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":1}}
        ),
    };
    defer client.session.?.deinit();
    try std.testing.expectError(error.Cancelled, client.waitUntilReady());
    try std.testing.expectEqual(@as(usize, 1), http.requests);
    try std.testing.expectEqual(@as(usize, 1), http.polls);

    http.reset();
    try std.testing.expectError(error.Cancelled, client.selectStreamMode(
        "https://example.invalid/",
        auth.bearer().?,
        640,
        480,
    ));
    try std.testing.expectEqual(@as(usize, 1), http.requests);
    try std.testing.expectEqual(@as(usize, 1), http.polls);
}

test "queue polling retains an assigned seat when a ready poll omits routing" {
    const http = @import("gfn_http_fake");
    http.reset();
    defer http.reset();
    http.cancel_on_poll = std.math.maxInt(usize);
    http.replyJson(
        \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":2,"connectionInfo":[],"sessionControlInfo":{"ip":"np-example.cloudmatchbeta.nvidiagrid.net"}}}
    );
    var auth = http.authClient(auth_client.Client);
    var client = Client{
        .allocator = std.testing.allocator,
        .auth = &auth,
        .ui = @ptrCast(auth.ui),
        .client_id = [_]u8{0} ** 37,
        .streaming_url = @constCast("https://example.invalid/"),
        .session = try protocol.parseSession(std.testing.allocator,
            \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":1,"connectionInfo":[{"usage":14,"ip":"203.0.113.10","port":443,"resourcePath":"/nvst/"},{"usage":2,"ip":"203.0.113.11","port":49005}]}}
        ),
    };
    defer client.session.?.deinit();
    try client.waitUntilReady();
    try std.testing.expectEqualStrings("wss://203.0.113.10:443/nvst/", client.session.?.signaling_url.?);
    try std.testing.expectEqualStrings("203.0.113.11", client.session.?.media_ip.?);
    try std.testing.expectEqual(@as(?u16, 49005), client.session.?.media_port);
    try std.testing.expectEqual(@as(usize, 1), http.requests);
}

test "a ready response without endpoints keeps polling until a seat endpoint arrives" {
    const http = @import("gfn_http_fake");
    http.reset();
    defer http.reset();
    http.cancel_on_poll = std.math.maxInt(usize);
    const Handler = struct {
        fn respond(_: []const u8, _: []const u8) void {
            http.replyJson(
                \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":2,"connectionInfo":[{"usage":14,"ip":"203.0.113.10","port":443,"resourcePath":"/nvst/"}]}}
            );
        }
    };
    http.on_request = Handler.respond;
    var auth = http.authClient(auth_client.Client);
    var client = Client{
        .allocator = std.testing.allocator,
        .auth = &auth,
        .ui = @ptrCast(auth.ui),
        .client_id = [_]u8{0} ** 37,
        .streaming_url = @constCast("https://example.invalid/"),
        .session = try protocol.parseSession(std.testing.allocator,
            \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":2}}
        ),
    };
    defer client.session.?.deinit();
    try client.waitUntilReady();
    try std.testing.expectEqualStrings("wss://203.0.113.10:443/nvst/", client.session.?.signaling_url.?);
    try std.testing.expectEqual(@as(usize, 1), http.requests);
}

test "a ready session exposes its control-host fallback without more polling" {
    const http = @import("gfn_http_fake");
    http.reset();
    defer http.reset();
    var auth = http.authClient(auth_client.Client);
    var client = Client{
        .allocator = std.testing.allocator,
        .auth = &auth,
        .ui = @ptrCast(auth.ui),
        .client_id = [_]u8{0} ** 37,
        .session = try protocol.parseSession(std.testing.allocator,
            \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":2,"sessionAdsRequired":false,"sessionControlInfo":{"ip":"np-example.cloudmatchbeta.nvidiagrid.net","port":443}}}
        ),
    };
    defer client.session.?.deinit();
    try client.waitUntilReady();
    try std.testing.expectEqualStrings("wss://np-example.cloudmatchbeta.nvidiagrid.net:443/nvst/", client.session.?.signaling_url.?);
    try std.testing.expectEqual(@as(usize, 0), http.requests);
    try std.testing.expectEqual(@as(usize, 0), http.polls);
}

test "a poll for another session is rejected without replacing owned state" {
    const http = @import("gfn_http_fake");
    http.reset();
    defer http.reset();
    http.cancel_on_poll = std.math.maxInt(usize);
    http.replyJson(
        \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"another-session","status":2,"sessionControlInfo":{"ip":"203.0.113.20"}}}
    );
    var auth = http.authClient(auth_client.Client);
    var client = Client{
        .allocator = std.testing.allocator,
        .auth = &auth,
        .ui = @ptrCast(auth.ui),
        .client_id = [_]u8{0} ** 37,
        .streaming_url = @constCast("https://example.invalid/"),
        .session = try protocol.parseSession(std.testing.allocator,
            \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":1,"sessionControlInfo":{"ip":"203.0.113.10"}}}
        ),
    };
    defer client.session.?.deinit();
    try std.testing.expectError(error.SessionIdentityChanged, client.waitUntilReady());
    try std.testing.expectEqualStrings("test-session", client.session.?.id);
    try std.testing.expectEqualStrings("wss://203.0.113.10:443/nvst/", client.session.?.signaling_url.?);
}

test "ended sessions stop polling and deletion accepts an empty success response" {
    const http = @import("gfn_http_fake");
    http.reset();
    var auth = http.authClient(auth_client.Client);
    var client = Client{
        .allocator = std.testing.allocator,
        .auth = &auth,
        .ui = @ptrCast(auth.ui),
        .client_id = [_]u8{0} ** 37,
        .streaming_url = @constCast("https://example.invalid/"),
        .session = try protocol.parseSession(std.testing.allocator,
            \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":4}}
        ),
    };
    defer if (client.session) |*session| session.deinit();
    try std.testing.expectError(error.SessionEnded, client.waitUntilReady());
    try std.testing.expectEqual(@as(usize, 0), http.requests);

    http.cancelled = true;
    http.replyNoContent();
    try client.stop();
    try std.testing.expect(client.session == null);
    try std.testing.expectEqual(@as(usize, 1), http.requests);
    try std.testing.expectEqual(@as(usize, 0), http.polls);
}

test "membership and region discovery requests preserve cancellation" {
    const http = @import("gfn_http_fake");
    http.reset();
    var auth = http.authClient(auth_client.Client);
    var client = Client{
        .allocator = std.testing.allocator,
        .auth = &auth,
        .ui = @ptrCast(auth.ui),
        .client_id = [_]u8{0} ** 37,
    };
    http.cancel_on_poll = 2;
    http.replyJson(
        \\{"requestStatus":{"statusCode":1,"serverId":"TEST"}}
    );
    try std.testing.expectError(error.Cancelled, client.selectStreamMode(
        "https://example.invalid/",
        auth.bearer().?,
        640,
        480,
    ));
    try std.testing.expectEqual(@as(usize, 2), http.requests);
    try std.testing.expectEqual(@as(usize, 2), http.polls);

    http.reset();
    try std.testing.expectError(error.Cancelled, client.resolveStreamingUrl(
        "https://example.invalid/",
        auth.bearer().?,
    ));
    try std.testing.expectEqual(@as(usize, 1), http.requests);
    try std.testing.expectEqual(@as(usize, 1), http.polls);
}

test "ready sessions still require ad admission and repeated pod IDs play only once" {
    const http = @import("gfn_http_fake");
    http.reset();
    http.cancel_on_poll = std.math.maxInt(usize);
    const Handler = struct {
        calls: usize = 0,
        fn run(pointer: *anyopaque, client: *Client, opportunity: ads.Opportunity, provider: u8) !void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            self.calls += 1;
            try std.testing.expectEqualStrings("pod", opportunity.id);
            try std.testing.expectEqual(@as(u8, 1), provider);
            http.replyJson("{\"requestStatus\":{\"statusCode\":1}}");
            try client.reportAd(opportunity.id, .{ .action = .cancel, .reason = "VAST_EMPTY_RESPONSE" });
            http.replyJson(
                \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":2,"sessionAdsRequired":false,"sessionControlInfo":{"ip":"np.example.nvidiagrid.net","port":443}}}
            );
        }
    };
    var handler = Handler{};
    var auth = http.authClient(auth_client.Client);
    var client = Client{ .allocator = std.testing.allocator, .auth = &auth, .ui = @ptrCast(auth.ui), .client_id = [_]u8{0} ** 37, .streaming_url = @constCast("https://np.example.nvidiagrid.net/"), .ad_handler = .{ .context = &handler, .run = Handler.run }, .session = try protocol.parseSession(std.testing.allocator,
        \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":2,"sessionAdsRequired":true,"adProvider":1,"sessionControlInfo":{"ip":"np.example.nvidiagrid.net","port":443},"sessionAds":[{"adId":"pod","adUrl":"https://example.invalid/tag"},{"adId":"pod","adUrl":"https://example.invalid/tag"}]}}
    ) };
    defer client.session.?.deinit();
    defer client.clearAds();
    try client.waitUntilReady();
    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(@as(usize, 2), http.requests);
    try std.testing.expect(!client.session.?.ads.?.required);
}

test "ad reports require a positive CloudMatch acknowledgement" {
    const http = @import("gfn_http_fake");
    http.reset();
    http.cancel_on_poll = std.math.maxInt(usize);
    var auth = http.authClient(auth_client.Client);
    var client = Client{ .allocator = std.testing.allocator, .auth = &auth, .ui = @ptrCast(auth.ui), .client_id = [_]u8{0} ** 37, .streaming_url = @constCast("https://np.example.nvidiagrid.net/"), .session = try protocol.parseSession(std.testing.allocator,
        \\{"requestStatus":{"statusCode":1},"session":{"sessionId":"test-session","status":1}}
    ) };
    defer client.session.?.deinit();
    const update = ads.Update{ .action = .finish, .watched_ms = 5000, .duration_ms = 5000 };
    for ([_][]const u8{ "{}", "{\"requestStatus\":{\"statusCode\":2}}", "{\"requestStatus\":{\"statusCode\":null}}" }) |body| {
        http.replyJson(body);
        try std.testing.expectError(error.AdUpdateRejected, client.reportAd("pod", update));
    }
    http.replyJson("{\"requestStatus\":{\"statusCode\":1}}");
    try client.reportAd("pod", update);
}

test "each stream snapshots preferences changed after provider creation" {
    const http = @import("gfn_http_fake");
    http.reset();
    defer http.reset();
    http.cancel_on_poll = std.math.maxInt(usize);
    const Handler = struct {
        var user_info = "{\"sub\":\"test-user\",\"age\":30}".*;

        fn respond(method: []const u8, url: []const u8) void {
            if (std.mem.eql(u8, method, "DELETE")) {
                http.replyNoContent();
            } else if (std.mem.endsWith(u8, url, "/userinfo")) {
                user_info = "{\"sub\":\"test-user\",\"age\":30}".*;
                http.replyJson(&user_info);
            } else if (std.mem.endsWith(u8, url, "/v2/serverInfo")) {
                http.replyJson("{\"requestStatus\":{\"statusCode\":1,\"serverId\":\"TEST\"}}");
            } else if (std.mem.indexOf(u8, url, "/v4/subscriptions?") != null) {
                http.replyJson(
                    \\{"features":{"resolutions":[
                    \\  {"widthInPixels":1024,"heightInPixels":768,"framesPerSecond":30,"isEntitled":true},
                    \\  {"widthInPixels":1024,"heightInPixels":768,"framesPerSecond":60,"isEntitled":true}
                    \\]}}
                );
            } else if (std.mem.eql(u8, method, "POST")) {
                http.replyJson("{\"requestStatus\":{\"statusCode\":1},\"session\":{\"sessionId\":\"test-session\",\"status\":1}}");
            } else http.response = null;
        }
    };
    http.on_request = Handler.respond;
    var auth = http.authClient(auth_client.Client);
    @memcpy(auth.device_id[0..36], "00000000-0000-4000-8000-000000000001");
    auth.provider = try @import("provider_protocol.zig").parsePreferredProvider(std.testing.allocator,
        \\{"gfnServiceInfo":{"gfnServiceEndpoints":[{"loginProviderCode":"NVIDIA","loginProviderDisplayName":"NVIDIA","idpId":"test","streamingServiceUrl":"https://np.example.nvidiagrid.net/"}]}}
    , .{});
    defer auth.provider.?.deinit();
    const client = try Client.create(std.testing.allocator, &auth, @ptrCast(auth.ui));
    defer client.destroy();

    var preferences = StreamPreferences{};
    for ([_]StreamPreferences{
        .{ .frames_per_second = 60, .max_bitrate_kbps = 16000 },
        .{ .frames_per_second = 30, .max_bitrate_kbps = 4000 },
    }) |changed| {
        preferences = changed;
        const before = http.requests;
        try client.start("12345", "Test game", 640, 480, preferences);
        try std.testing.expectEqual(@as(usize, 5), http.requests - before);
        try std.testing.expectEqual(preferences.frames_per_second, client.streamFramesPerSecond());
        try std.testing.expectEqualDeep(preferences, client.stream_preferences);
        const body = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, http.last_body[0..http.last_body_length], .{});
        defer body.deinit();
        const monitors = body.value.object.get("sessionRequestData").?.object.get("clientRequestMonitorSettings").?.array;
        try std.testing.expectEqual(@as(i64, preferences.frames_per_second), monitors.items[0].object.get("framesPerSecond").?.integer);

        preferences.max_bitrate_kbps = 20000;
        try std.testing.expectEqual(changed.max_bitrate_kbps, client.stream_preferences.max_bitrate_kbps);
        try client.stop();
    }
}

test "stream start rejects invalid preferences before network requests" {
    const http = @import("gfn_http_fake");
    http.reset();
    var auth = http.authClient(auth_client.Client);
    const client = try Client.create(std.testing.allocator, &auth, @ptrCast(auth.ui));
    defer client.destroy();
    try std.testing.expectError(error.InvalidStreamPreferences, client.start("12345", "Test", 640, 480, .{ .frames_per_second = 1 }));
    try std.testing.expectError(error.InvalidStreamPreferences, client.start("12345", "Test", 640, 480, .{ .max_bitrate_kbps = std.math.maxInt(u32) }));
    try std.testing.expectEqual(@as(usize, 0), http.requests);
}

test "entitlement fallback does not overwrite requested preferences" {
    const http = @import("gfn_http_fake");
    http.reset();
    defer http.reset();
    http.cancel_on_poll = std.math.maxInt(usize);
    http.replyJson(
        \\{"requestStatus":{"statusCode":1,"serverId":"TEST"},"features":{"resolutions":[
        \\  {"widthInPixels":1024,"heightInPixels":768,"framesPerSecond":30,"isEntitled":true}
        \\]}}
    );
    var auth = http.authClient(auth_client.Client);
    var client = Client{ .allocator = std.testing.allocator, .auth = &auth, .ui = @ptrCast(auth.ui), .client_id = [_]u8{0} ** 37, .stream_preferences = .{ .frames_per_second = 60, .max_bitrate_kbps = 12000 } };
    try client.selectStreamMode("https://np.example.nvidiagrid.net/", auth.bearer().?, 640, 480);
    try std.testing.expectEqual(@as(usize, 2), http.requests);
    try std.testing.expectEqual(@as(u16, 30), client.streamFramesPerSecond());
    try std.testing.expectEqual(@as(u16, 60), client.stream_preferences.frames_per_second);
}
