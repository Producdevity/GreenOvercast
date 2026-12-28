const std = @import("std");
const controls = @import("control_icons.zig");
const navigation = @import("navigation_repeat.zig");
const font = @import("pixel_font.zig");
const provider_badge = @import("provider_badge.zig");
const settings = @import("persistent_settings.zig");
const gfn_stream_preferences = @import("gfn_stream_preferences");
const style = @import("view_style.zig");

const c = @cImport({
    @cInclude("SDL2/SDL.h");
    @cInclude("controller.h");
});

pub const Result = enum {
    back,
    switch_provider,
    sign_out,
    cancelled,
};

const StopRequested = ?*const fn (?*anyopaque) callconv(.c) c_int;

const Row = enum {
    face_buttons,
    artwork,
    framerate,
    bitrate,
    video_decoder,
    smooth_video,
    service,
    sign_out,
};

const bitrate_choices = gfn_stream_preferences.bitrate_choices_kbps;

const Adjustment = enum { decrease, increase };

fn rowsFor(provider: provider_badge.Provider) []const Row {
    return switch (provider) {
        .xbox => &.{ .face_buttons, .artwork, .video_decoder, .smooth_video, .service, .sign_out },
        .geforce_now => &.{ .face_buttons, .artwork, .framerate, .bitrate, .video_decoder, .smooth_video, .service, .sign_out },
    };
}

fn adjustBitrate(current: u32, adjustment: Adjustment) u32 {
    const index = std.mem.indexOfScalar(u32, &bitrate_choices, current) orelse return bitrate_choices[0];
    const offset: usize = if (adjustment == .decrease) bitrate_choices.len - 1 else 1;
    return bitrate_choices[(index + offset) % bitrate_choices.len];
}

const Action = enum {
    none,
    switch_provider,
    sign_out,
};

pub fn run(
    renderer_pointer: *anyopaque,
    controller_pointer: *anyopaque,
    store: *settings.Store,
    provider: provider_badge.Provider,
    stop_requested: StopRequested,
    stop_context: ?*anyopaque,
) Result {
    const renderer: *c.SDL_Renderer = @ptrCast(@alignCast(renderer_pointer));
    const controller: *c.GoControllerInput = @ptrCast(@alignCast(controller_pointer));
    var selected = Row.face_buttons;
    var repeat = navigation.Repeater{};
    var axis_latch = navigation.AxisLatch{};
    var dirty = true;
    while (true) {
        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event) != 0) {
            c.go_controller_input_handle_event(controller, &event);
            if (event.type == c.SDL_QUIT) return .cancelled;
            if (event.type == c.SDL_KEYDOWN) switch (event.key.keysym.sym) {
                c.SDLK_ESCAPE => return .back,
                c.SDLK_UP => selected = previousRow(provider, selected),
                c.SDLK_DOWN => selected = nextRow(provider, selected),
                c.SDLK_RETURN => {
                    const action = activate(selected, controller, store, provider, .increase);
                    if (resolveAction(action, renderer, controller, store.face_buttons, stop_requested, stop_context)) |result|
                        return result;
                    dirty = true;
                },
                else => {},
            };
            if (event.type == c.SDL_KEYDOWN) dirty = true;
            if (event.type == c.SDL_CONTROLLERBUTTONDOWN and
                c.go_controller_input_event_is_active(controller, &event) != 0)
            {
                const button = c.go_controller_input_map_button(controller, event.cbutton.button);
                switch (button) {
                    c.SDL_CONTROLLER_BUTTON_B => return .back,
                    c.SDL_CONTROLLER_BUTTON_A => {
                        const action = activate(selected, controller, store, provider, .increase);
                        if (resolveAction(action, renderer, controller, store.face_buttons, stop_requested, stop_context)) |result|
                            return result;
                        dirty = true;
                    },
                    c.SDL_CONTROLLER_BUTTON_DPAD_UP => {
                        selected = previousRow(provider, selected);
                        repeat.begin(.up, c.SDL_GetTicks());
                    },
                    c.SDL_CONTROLLER_BUTTON_DPAD_DOWN => {
                        selected = nextRow(provider, selected);
                        repeat.begin(.down, c.SDL_GetTicks());
                    },
                    c.SDL_CONTROLLER_BUTTON_DPAD_LEFT, c.SDL_CONTROLLER_BUTTON_DPAD_RIGHT => {
                        if (selected != .service and selected != .sign_out) {
                            const adjustment: Adjustment = if (button == c.SDL_CONTROLLER_BUTTON_DPAD_LEFT) .decrease else .increase;
                            _ = activate(selected, controller, store, provider, adjustment);
                        }
                    },
                    else => {},
                }
                dirty = true;
            }
        }
        if (shouldStop(stop_requested, stop_context) or
            c.go_controller_input_exit_held(controller, 1000) != 0) return .cancelled;

        const direction = heldDirection(controller, &axis_latch);
        if (repeat.update(direction, c.SDL_GetTicks())) {
            if (direction == .up) {
                selected = previousRow(provider, selected);
                dirty = true;
            }
            if (direction == .down) {
                selected = nextRow(provider, selected);
                dirty = true;
            }
        }
        if (dirty) {
            draw(renderer, store, provider, selected);
            dirty = false;
        }
        c.SDL_Delay(16);
    }
}

fn activate(
    row: Row,
    controller: *c.GoControllerInput,
    store: *settings.Store,
    provider: provider_badge.Provider,
    adjustment: Adjustment,
) Action {
    switch (row) {
        .face_buttons => {
            store.face_buttons = if (store.face_buttons == .system) .swapped else .system;
            c.go_controller_input_set_face_button_mode(
                controller,
                if (store.face_buttons == .system) c.GO_FACE_BUTTON_MODE_SYSTEM else c.GO_FACE_BUTTON_MODE_SWAPPED,
            );
        },
        .artwork => store.artwork_enabled = !store.artwork_enabled,
        .video_decoder => store.video_decoder = if (store.video_decoder == .auto) .software else .auto,
        .smooth_video => store.smooth_video = !store.smooth_video,
        .framerate, .bitrate => if (!changeStreamQuality(row, provider, store, adjustment)) return .none,
        .service => return .switch_provider,
        .sign_out => return .sign_out,
    }
    store.save() catch std.debug.print("Settings could not be saved\n", .{});
    return .none;
}

fn changeStreamQuality(row: Row, provider: provider_badge.Provider, store: *settings.Store, adjustment: Adjustment) bool {
    if (provider != .geforce_now) return false;
    switch (row) {
        .framerate => store.geforce_now.frames_per_second = if (store.geforce_now.frames_per_second == 60) 30 else 60,
        .bitrate => store.geforce_now.max_bitrate_kbps = adjustBitrate(store.geforce_now.max_bitrate_kbps, adjustment),
        else => return false,
    }
    return true;
}

fn resolveAction(
    action: Action,
    renderer: *c.SDL_Renderer,
    controller: *c.GoControllerInput,
    face_buttons: settings.FaceButtonMode,
    stop_requested: StopRequested,
    stop_context: ?*anyopaque,
) ?Result {
    return switch (action) {
        .none => null,
        .switch_provider => .switch_provider,
        .sign_out => result: {
            const confirmation = confirmSignOut(
                renderer,
                controller,
                face_buttons,
                stop_requested,
                stop_context,
            );
            break :result if (confirmation == .back) null else confirmation;
        },
    };
}

fn previousRow(provider: provider_badge.Provider, row: Row) Row {
    const rows = rowsFor(provider);
    const index = std.mem.indexOfScalar(Row, rows, row) orelse return rows[0];
    return rows[(index + rows.len - 1) % rows.len];
}

fn nextRow(provider: provider_badge.Provider, row: Row) Row {
    const rows = rowsFor(provider);
    const index = std.mem.indexOfScalar(Row, rows, row) orelse return rows[0];
    return rows[(index + 1) % rows.len];
}

fn heldDirection(controller: *c.GoControllerInput, latch: *navigation.AxisLatch) navigation.Direction {
    if (c.go_controller_input_button_pressed(controller, c.SDL_CONTROLLER_BUTTON_DPAD_UP) != 0) return .up;
    if (c.go_controller_input_button_pressed(controller, c.SDL_CONTROLLER_BUTTON_DPAD_DOWN) != 0) return .down;
    return switch (latch.update(c.go_controller_input_axis(controller, c.SDL_CONTROLLER_AXIS_LEFTY))) {
        -1 => .up,
        1 => .down,
        else => .none,
    };
}

fn draw(
    renderer: *c.SDL_Renderer,
    store: *const settings.Store,
    provider: provider_badge.Provider,
    selected: Row,
) void {
    style.setColor(renderer, style.background());
    _ = c.SDL_RenderClear(renderer);
    style.setColor(renderer, style.panel());
    var header = c.SDL_Rect{ .x = 0, .y = 0, .w = style.display_width, .h = 68 };
    var footer = c.SDL_Rect{ .x = 0, .y = 424, .w = style.display_width, .h = 56 };
    _ = c.SDL_RenderFillRect(renderer, &header);
    _ = c.SDL_RenderFillRect(renderer, &footer);
    font.text(renderer, 18, 14, 4, "SETTINGS", style.bright());
    provider_badge.draw(renderer, provider);

    var fps_buffer: [16]u8 = undefined;
    const fps_text = std.fmt.bufPrintZ(&fps_buffer, "{d} FPS", .{store.geforce_now.frames_per_second}) catch unreachable;
    var bitrate_buffer: [16]u8 = undefined;
    const bitrate_text = std.fmt.bufPrintZ(&bitrate_buffer, "{d} MBPS", .{store.geforce_now.max_bitrate_kbps / 1000}) catch unreachable;

    for (rowsFor(provider), 0..) |row, index| {
        const label: [*:0]const u8, const value: [*:0]const u8 = switch (row) {
            .face_buttons => .{ "FACE BUTTONS", if (store.face_buttons == .system) "SYSTEM" else "SWAPPED" },
            .artwork => .{ "GAME ARTWORK", if (store.artwork_enabled) "ON" else "OFF" },
            .framerate => .{ "TARGET FRAMERATE", fps_text },
            .bitrate => .{ "MAX BITRATE", bitrate_text },
            .video_decoder => .{ "VIDEO DECODER", if (store.video_decoder == .auto) "AUTO" else "SOFTWARE" },
            .smooth_video => .{ "SMOOTH VIDEO", if (store.smooth_video) "ON" else "OFF" },
            .service => .{ "STREAMING SERVICE", if (provider == .xbox) "XBOX" else "GEFORCE NOW" },
            .sign_out => .{ "ACCOUNT", "SIGN OUT" },
        };
        drawRow(renderer, rowTop(index), label, value, selected == row);
    }

    drawMappingExplanation(renderer, store.face_buttons);
    drawRowHint(renderer, selected);
    const prompts = [_]controls.Prompt{
        controls.Prompt.one(controls.face(store.face_buttons, .a), "CHANGE"),
        controls.Prompt.one(.dpad, "MOVE"),
        controls.Prompt.one(controls.face(store.face_buttons, .b), "BACK"),
    };
    controls.drawRow(renderer, 16, 435, &prompts, style.bright());
    c.SDL_RenderPresent(renderer);
}

fn rowTop(index: usize) c_int {
    return 78 + @as(c_int, @intCast(index)) * 42;
}

fn drawRowHint(renderer: *c.SDL_Renderer, selected: Row) void {
    const lines: [2][*:0]const u8 = switch (selected) {
        .framerate, .bitrate => .{ "APPLIES TO THE", "NEXT GFN STREAM" },
        .video_decoder => .{ "SOFTWARE: FIXES", "BLOCKY, MORE CPU" },
        .smooth_video => .{ "ON: FEWER SKIPS,", "MORE DELAY" },
        else => return,
    };
    font.text(renderer, 390, 360, 2, lines[0], style.muted());
    font.text(renderer, 390, 382, 2, lines[1], style.muted());
}

fn drawRow(renderer: *c.SDL_Renderer, y: c_int, label: [*:0]const u8, value: [*:0]const u8, selected: bool) void {
    if (selected) {
        style.setColor(renderer, style.selection());
        var rect = c.SDL_Rect{ .x = 18, .y = y, .w = 344, .h = 42 };
        _ = c.SDL_RenderFillRect(renderer, &rect);
        style.setColor(renderer, style.accent());
        var bar = c.SDL_Rect{ .x = 18, .y = y, .w = 5, .h = 42 };
        _ = c.SDL_RenderFillRect(renderer, &bar);
    }
    font.text(renderer, 34, y + 6, 2, label, selectedColor(selected));
    const value_width = font.textWidth(value, 2);
    font.text(renderer, 348 - value_width, y + 22, 2, value, if (selected) style.accent() else style.muted());
}

fn selectedColor(selected: bool) style.Color {
    return if (selected) style.bright() else style.muted();
}

fn drawMappingExplanation(renderer: *c.SDL_Renderer, mode: settings.FaceButtonMode) void {
    font.text(renderer, 390, 96, 2, "INPUT MAPPING", style.muted());
    if (mode == .system) {
        font.text(renderer, 390, 142, 2, "SYSTEM", style.bright());
        controls.drawIcon(renderer, 390, 176, .a, style.accent());
        controls.drawIcon(renderer, 416, 176, .b, style.accent());
        controls.drawIcon(renderer, 442, 176, .x, style.accent());
        controls.drawIcon(renderer, 468, 176, .y, style.accent());
        font.text(renderer, 390, 208, 2, "CFW BUTTON MAP", style.muted());
    } else {
        font.text(renderer, 390, 142, 2, "SWAPPED", style.bright());
        controls.drawSwapPair(renderer, 390, 176, .a, .b, style.accent());
        controls.drawSwapPair(renderer, 390, 208, .x, .y, style.accent());
    }
    font.text(renderer, 390, 270, 2, "USE SWAPPED", style.muted());
    font.text(renderer, 390, 292, 2, "ONLY IF BUTTONS", style.muted());
    font.text(renderer, 390, 314, 2, "ARE REVERSED", style.muted());
}

test "provider navigation visits only visible settings rows" {
    for ([_]provider_badge.Provider{ .xbox, .geforce_now }) |provider| {
        const rows = rowsFor(provider);
        for (rows, 0..) |row, index| {
            try std.testing.expectEqual(rows[(index + 1) % rows.len], nextRow(provider, row));
            try std.testing.expectEqual(rows[(index + rows.len - 1) % rows.len], previousRow(provider, row));
        }
    }
    try std.testing.expectEqualSlices(Row, &.{ .face_buttons, .artwork, .video_decoder, .smooth_video, .service, .sign_out }, rowsFor(.xbox));
    try std.testing.expectEqualSlices(Row, &.{ .face_buttons, .artwork, .framerate, .bitrate, .video_decoder, .smooth_video, .service, .sign_out }, rowsFor(.geforce_now));
}

test "Xbox settings cannot change GFN quality" {
    var store = settings.Store{};
    const before = store.geforce_now;
    for ([_]Adjustment{ .decrease, .increase }) |adjustment| {
        try std.testing.expect(!changeStreamQuality(.framerate, .xbox, &store, adjustment));
        try std.testing.expect(!changeStreamQuality(.bitrate, .xbox, &store, adjustment));
    }
    try std.testing.expectEqualDeep(before, store.geforce_now);
    try std.testing.expect(changeStreamQuality(.framerate, .geforce_now, &store, .increase));
    try std.testing.expectEqual(@as(u16, 60), store.geforce_now.frames_per_second);
    try std.testing.expect(changeStreamQuality(.bitrate, .geforce_now, &store, .increase));
    try std.testing.expectEqual(@as(u32, 8000), store.geforce_now.max_bitrate_kbps);
    try std.testing.expect(!changeStreamQuality(.bitrate, .xbox, &store, .decrease));
    try std.testing.expectEqual(@as(u32, 8000), store.geforce_now.max_bitrate_kbps);
    for (0..bitrate_choices.len) |_| _ = changeStreamQuality(.bitrate, .geforce_now, &store, .increase);
    try std.testing.expectEqual(@as(u32, 8000), store.geforce_now.max_bitrate_kbps);
    _ = changeStreamQuality(.framerate, .geforce_now, &store, .decrease);
    try std.testing.expectEqual(@as(u16, 30), store.geforce_now.frames_per_second);
    try std.testing.expectEqual(settings.FaceButtonMode.system, store.face_buttons);
    try std.testing.expect(store.artwork_enabled);
}

test "bitrate adjustments follow direction and wrap at both ends" {
    for (bitrate_choices, 0..) |value, index| {
        const lower = bitrate_choices[(index + bitrate_choices.len - 1) % bitrate_choices.len];
        const higher = bitrate_choices[(index + 1) % bitrate_choices.len];
        try std.testing.expectEqual(lower, adjustBitrate(value, .decrease));
        try std.testing.expectEqual(higher, adjustBitrate(value, .increase));
        try std.testing.expectEqual(value, adjustBitrate(lower, .increase));
        try std.testing.expectEqual(value, adjustBitrate(higher, .decrease));
    }
    var store = settings.Store{};
    store.geforce_now.max_bitrate_kbps = 4000;
    try std.testing.expect(changeStreamQuality(.bitrate, .geforce_now, &store, .decrease));
    try std.testing.expectEqual(@as(u32, 20000), store.geforce_now.max_bitrate_kbps);
    try std.testing.expect(changeStreamQuality(.bitrate, .geforce_now, &store, .increase));
    try std.testing.expectEqual(@as(u32, 4000), store.geforce_now.max_bitrate_kbps);
    try std.testing.expectEqual(@as(u16, 30), store.geforce_now.frames_per_second);
    try std.testing.expectEqual(settings.FaceButtonMode.system, store.face_buttons);
    try std.testing.expect(store.artwork_enabled);
}

test "settings render only the active provider's rows" {
    const surface = c.SDL_CreateRGBSurfaceWithFormat(0, 640, 480, 32, c.SDL_PIXELFORMAT_RGBA32) orelse return error.SurfaceCreationFailed;
    defer c.SDL_FreeSurface(surface);
    const renderer = c.SDL_CreateSoftwareRenderer(surface) orelse return error.RendererCreationFailed;
    defer c.SDL_DestroyRenderer(renderer);
    const store = settings.Store{};
    const accent = style.accent();
    const selected_pixel = c.SDL_MapRGBA(surface.*.format, accent.r, accent.g, accent.b, accent.a);
    const pixels: [*]const u32 = @ptrCast(@alignCast(surface.*.pixels));
    const stride: usize = @intCast(@divExact(surface.*.pitch, 4));

    for ([_]provider_badge.Provider{ .xbox, .geforce_now }) |provider| {
        const rows = rowsFor(provider);
        for (rows) |selected| {
            draw(renderer, &store, provider, selected);
            for (rows, 0..) |row, index| {
                const y: usize = @intCast(rowTop(index) + 1);
                try std.testing.expectEqual(row == selected, pixels[y * stride + 20] == selected_pixel);
            }
            const below: usize = @intCast(rowTop(rows.len) + 1);
            try std.testing.expect(below < 424);
            try std.testing.expect(pixels[below * stride + 20] != selected_pixel);
        }
    }
}

fn confirmSignOut(
    renderer: *c.SDL_Renderer,
    controller: *c.GoControllerInput,
    face_buttons: settings.FaceButtonMode,
    stop_requested: StopRequested,
    stop_context: ?*anyopaque,
) Result {
    style.setColor(renderer, style.background());
    _ = c.SDL_RenderClear(renderer);
    font.text(renderer, 164, 174, 4, "SIGN OUT?", style.bright());
    font.text(renderer, 128, 242, 2, "YOU WILL NEED TO SIGN IN AGAIN", style.muted());
    const prompts = [_]controls.Prompt{
        controls.Prompt.one(controls.face(face_buttons, .a), "YES"),
        controls.Prompt.one(controls.face(face_buttons, .b), "NO"),
    };
    controls.drawCenteredRow(renderer, 319, &prompts, style.accent());
    c.SDL_RenderPresent(renderer);
    while (true) {
        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event) != 0) {
            c.go_controller_input_handle_event(controller, &event);
            if (event.type == c.SDL_QUIT) return .cancelled;
            if (event.type == c.SDL_KEYDOWN) switch (event.key.keysym.sym) {
                c.SDLK_RETURN => return .sign_out,
                c.SDLK_ESCAPE => return .back,
                else => {},
            };
            if (event.type == c.SDL_CONTROLLERBUTTONDOWN and
                c.go_controller_input_event_is_active(controller, &event) != 0)
            {
                const button = c.go_controller_input_map_button(controller, event.cbutton.button);
                if (button == c.SDL_CONTROLLER_BUTTON_A) return .sign_out;
                if (button == c.SDL_CONTROLLER_BUTTON_B) return .back;
            }
        }
        if (shouldStop(stop_requested, stop_context) or
            c.go_controller_input_exit_held(controller, 1000) != 0) return .cancelled;
        c.SDL_Delay(16);
    }
}

fn shouldStop(callback: StopRequested, context: ?*anyopaque) bool {
    return if (callback) |stop| stop(context) != 0 else false;
}
