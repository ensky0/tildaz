//! #929 — COSMIC 워크스페이스의 타일링 상태표.
//!
//! 타일링을 켠 워크스페이스에서는 터미널이 다른 창 뒤로 물러나지 않는다 (타일 창이 화면을 다 채워
//! 터미널이 통째로 가려진다 — SPEC §3 의 z-order 노트). 그 판정에 쓴다.
//!
//! 설정 파일 (`autotile`) 로는 알 수 없다. "워크스페이스마다 따로" (`autotile_behavior =
//! PerWorkspace`) 에서 `Super+Y` 는 지금 워크스페이스만 바꾸고 파일을 쓰지 않는다 (2026-12-25
//! COSMIC 1.12.0 실기). 그래서 cosmic-comp 이 내주는 두 프로토콜의 이벤트를 받아 적는다.
//!
//! - `ext_workspace_manager_v1` — 그룹 (화면 묶음) · 워크스페이스 · 어느 것이 활성인지.
//! - `zcosmic_workspace_manager_v2` — 워크스페이스마다의 `tiling_state`.
//!
//! Wayland 연결과 떨어진 순수 상태표다. 요청을 보내는 일 (`get_cosmic_workspace` · destroy) 은
//! `Effect` 로 돌려주고 부른 쪽 (`wayland_minimal.zig`) 이 보낸다.

const std = @import("std");

const max_groups = 16;
const max_workspaces = 128;
const max_group_outputs = 8;

// 이벤트 opcode — 프로토콜 XML 에 적힌 순서다.
const manager_event_workspace_group = 0;
const manager_event_workspace = 1;
const manager_event_finished = 3;

const group_event_output_enter = 1;
const group_event_output_leave = 2;
const group_event_workspace_enter = 3;
const group_event_workspace_leave = 4;
const group_event_removed = 5;

const workspace_event_state = 3;
const workspace_event_removed = 5;
const workspace_state_active = 1;

const cosmic_handle_event_tiling_state = 1;
const cosmic_tiling_enabled = 1;

// 요청 opcode (destructor).
const group_request_destroy = 1;
const workspace_request_destroy = 0;
const cosmic_handle_request_destroy = 0;

/// `zcosmic_workspace_manager_v2.get_cosmic_workspace(new_id, workspace)`.
pub const cosmic_manager_request_get_cosmic_workspace = 0;
/// `get_cosmic_workspace` 가 v2 부터다.
pub const cosmic_manager_min_version = 2;

pub const Destroy = struct { id: u32 = 0, opcode: u16 = 0 };

pub const Effect = struct {
    /// 새 워크스페이스의 id. 부른 쪽이 `get_cosmic_workspace` 를 보내고 `attachCosmic` 으로 알려 준다.
    new_workspace: u32 = 0,
    /// 서버가 없앤 객체. 부른 쪽이 destroy 요청을 보낸다 (id 가 0 이면 빈 칸).
    destroy: [2]Destroy = @splat(.{}),
    /// 판정 (`tiling`) 이 바뀌었을 수 있다.
    changed: bool = false,
};

const Group = struct {
    id: u32 = 0,
    outputs: [max_group_outputs]u32 = @splat(0),
};

const Workspace = struct {
    id: u32 = 0,
    cosmic_id: u32 = 0,
    group_id: u32 = 0,
    active: bool = false,
    tiling: ?bool = null,
};

pub const Tracker = struct {
    manager_id: u32 = 0,
    cosmic_manager_id: u32 = 0,
    groups: [max_groups]Group = @splat(.{}),
    workspaces: [max_workspaces]Workspace = @splat(.{}),
    /// 표가 넘쳐 객체 하나를 못 적었다. 그 뒤의 답은 믿을 수 없어 모른다고 답한다.
    overflowed: bool = false,

    pub fn bound(self: *const Tracker) bool {
        return self.manager_id != 0;
    }

    /// 이 id 의 이벤트를 이 표가 받는가.
    pub fn owns(self: *const Tracker, id: u32) bool {
        if (self.manager_id == 0 or id == 0) return false;
        if (id == self.manager_id) return true;
        for (&self.groups) |*g| if (g.id == id) return true;
        for (&self.workspaces) |*w| if (w.id == id or w.cosmic_id == id) return true;
        return false;
    }

    /// 부른 쪽이 `get_cosmic_workspace` 로 만든 객체의 id 를 적는다.
    pub fn attachCosmic(self: *Tracker, workspace_id: u32, cosmic_id: u32) void {
        if (self.findWorkspace(workspace_id)) |w| w.cosmic_id = cosmic_id;
    }

    pub fn handleEvent(self: *Tracker, id: u32, opcode: u16, payload: []const u8) Effect {
        var effect: Effect = .{};
        if (id == self.manager_id) {
            switch (opcode) {
                manager_event_workspace_group => {
                    const new_id = arg(payload, 0) orelse return effect;
                    if (self.emptyGroup()) |g| g.* = .{ .id = new_id } else self.overflowed = true;
                },
                manager_event_workspace => {
                    const new_id = arg(payload, 0) orelse return effect;
                    if (self.emptyWorkspace()) |w| {
                        w.* = .{ .id = new_id };
                        effect.new_workspace = new_id;
                    } else self.overflowed = true;
                },
                // 서버가 manager 를 없앴다 (destructor 이벤트). 표를 비우면 `tiling` 이 모른다고 답한다.
                manager_event_finished => self.* = .{},
                else => {},
            }
            effect.changed = true;
            return effect;
        }
        if (self.findGroup(id)) |g| {
            switch (opcode) {
                group_event_output_enter => {
                    const output = arg(payload, 0) orelse return effect;
                    if (std.mem.findScalar(u32, &g.outputs, output) == null) {
                        if (std.mem.findScalar(u32, &g.outputs, 0)) |i| g.outputs[i] = output else self.overflowed = true;
                    }
                },
                group_event_output_leave => {
                    const output = arg(payload, 0) orelse return effect;
                    if (std.mem.findScalar(u32, &g.outputs, output)) |i| g.outputs[i] = 0;
                },
                group_event_workspace_enter => {
                    const workspace = arg(payload, 0) orelse return effect;
                    if (self.findWorkspace(workspace)) |w| w.group_id = id;
                },
                group_event_workspace_leave => {
                    const workspace = arg(payload, 0) orelse return effect;
                    if (self.findWorkspace(workspace)) |w| {
                        if (w.group_id == id) w.group_id = 0;
                    }
                },
                group_event_removed => {
                    for (&self.workspaces) |*w| {
                        if (w.group_id == id) w.group_id = 0;
                    }
                    g.* = .{};
                    effect.destroy[0] = .{ .id = id, .opcode = group_request_destroy };
                },
                else => return effect,
            }
            effect.changed = true;
            return effect;
        }
        for (&self.workspaces) |*w| {
            if (w.id == id) {
                switch (opcode) {
                    workspace_event_state => {
                        const state = arg(payload, 0) orelse return effect;
                        w.active = (state & workspace_state_active) != 0;
                    },
                    workspace_event_removed => {
                        // 확장 객체를 먼저 없앤다 — 그것이 가리키는 워크스페이스보다 오래 살지 않게.
                        if (w.cosmic_id != 0) effect.destroy[0] = .{ .id = w.cosmic_id, .opcode = cosmic_handle_request_destroy };
                        effect.destroy[1] = .{ .id = id, .opcode = workspace_request_destroy };
                        w.* = .{};
                    },
                    else => return effect,
                }
                effect.changed = true;
                return effect;
            }
            if (w.cosmic_id == id) {
                if (opcode != cosmic_handle_event_tiling_state) return effect;
                const state = arg(payload, 0) orelse return effect;
                w.tiling = state == cosmic_tiling_enabled;
                effect.changed = true;
                return effect;
            }
        }
        return effect;
    }

    /// 이 화면 (`wl_output` 객체 id) 의 활성 워크스페이스가 타일링인가. 모르면 `null`.
    ///
    /// 모르는 경우: 프로토콜이 없다 · 표가 넘쳤다 · 화면이 어느 그룹에도 없다 · 활성 워크스페이스가
    /// 없거나 타일링 상태를 아직 못 받았다 · 한 그룹의 활성 워크스페이스들이 서로 다른 답을 한다.
    pub fn tiling(self: *const Tracker, output_id: u32) ?bool {
        if (self.manager_id == 0 or self.overflowed or output_id == 0) return null;
        const group_id = for (&self.groups) |*g| {
            if (g.id != 0 and std.mem.findScalar(u32, &g.outputs, output_id) != null) break g.id;
        } else return null;
        var answer: ?bool = null;
        for (&self.workspaces) |*w| {
            if (w.id == 0 or w.group_id != group_id or !w.active) continue;
            const state = w.tiling orelse return null;
            if (answer) |prev| {
                if (prev != state) return null;
            }
            answer = state;
        }
        return answer;
    }

    fn findGroup(self: *Tracker, id: u32) ?*Group {
        if (id == 0) return null;
        for (&self.groups) |*g| if (g.id == id) return g;
        return null;
    }

    fn emptyGroup(self: *Tracker) ?*Group {
        for (&self.groups) |*g| if (g.id == 0) return g;
        return null;
    }

    fn findWorkspace(self: *Tracker, id: u32) ?*Workspace {
        if (id == 0) return null;
        for (&self.workspaces) |*w| if (w.id == id) return w;
        return null;
    }

    fn emptyWorkspace(self: *Tracker) ?*Workspace {
        for (&self.workspaces) |*w| if (w.id == 0) return w;
        return null;
    }
};

/// payload 의 `index` 번째 u32 인자. Wayland 는 기기의 바이트 순서로 보낸다.
fn arg(payload: []const u8, index: usize) ?u32 {
    const start = index * 4;
    if (payload.len < start + 4) return null;
    return std.mem.readInt(u32, payload[start..][0..4], @import("builtin").cpu.arch.endian());
}

fn word(value: u32) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, @import("builtin").cpu.arch.endian());
    return bytes;
}

const test_manager = 30;
const test_cosmic_manager = 31;
const test_output = 12;

/// 화면 하나 · 그룹 하나 · 워크스페이스 둘 (첫째가 활성) 인 표. 워크스페이스 id 는 서버 범위다.
fn testTracker() Tracker {
    var t: Tracker = .{ .manager_id = test_manager, .cosmic_manager_id = test_cosmic_manager };
    _ = t.handleEvent(test_manager, manager_event_workspace_group, &word(0xff000001));
    _ = t.handleEvent(0xff000001, group_event_output_enter, &word(test_output));
    inline for (.{ 0xff000002, 0xff000003 }, .{ 40, 41 }) |ws, cosmic| {
        const effect = t.handleEvent(test_manager, manager_event_workspace, &word(ws));
        std.debug.assert(effect.new_workspace == ws);
        t.attachCosmic(ws, cosmic);
        _ = t.handleEvent(0xff000001, group_event_workspace_enter, &word(ws));
        _ = t.handleEvent(cosmic, cosmic_handle_event_tiling_state, &word(0));
    }
    _ = t.handleEvent(0xff000002, workspace_event_state, &word(workspace_state_active));
    _ = t.handleEvent(0xff000003, workspace_event_state, &word(0));
    return t;
}

test "#929 tiling follows the active workspace of the output's group" {
    var t = testTracker();
    try std.testing.expectEqual(@as(?bool, false), t.tiling(test_output));

    // Super+Y — 지금 워크스페이스만 타일링으로 바뀐다.
    try std.testing.expect(t.handleEvent(40, cosmic_handle_event_tiling_state, &word(cosmic_tiling_enabled)).changed);
    try std.testing.expectEqual(@as(?bool, true), t.tiling(test_output));

    // 타일링이 꺼진 다른 워크스페이스로 옮긴다.
    _ = t.handleEvent(0xff000002, workspace_event_state, &word(0));
    _ = t.handleEvent(0xff000003, workspace_event_state, &word(workspace_state_active));
    try std.testing.expectEqual(@as(?bool, false), t.tiling(test_output));
}

test "#929 tiling is unknown without the protocol, the output or a state" {
    const unbound: Tracker = .{};
    try std.testing.expect(unbound.tiling(test_output) == null);
    try std.testing.expect(!unbound.owns(0xff000001));

    var t = testTracker();
    try std.testing.expect(t.tiling(0) == null);
    try std.testing.expect(t.tiling(99) == null); // 어느 그룹에도 없는 화면

    // 활성 워크스페이스가 없다.
    _ = t.handleEvent(0xff000002, workspace_event_state, &word(0));
    try std.testing.expect(t.tiling(test_output) == null);

    // 활성인데 타일링 상태를 아직 못 받았다.
    const effect = t.handleEvent(test_manager, manager_event_workspace, &word(0xff000004));
    try std.testing.expectEqual(@as(u32, 0xff000004), effect.new_workspace);
    _ = t.handleEvent(0xff000001, group_event_workspace_enter, &word(0xff000004));
    _ = t.handleEvent(0xff000004, workspace_event_state, &word(workspace_state_active));
    try std.testing.expect(t.tiling(test_output) == null);
}

test "#929 two active workspaces in one group must agree" {
    var t = testTracker();
    _ = t.handleEvent(0xff000003, workspace_event_state, &word(workspace_state_active));
    try std.testing.expectEqual(@as(?bool, false), t.tiling(test_output));
    _ = t.handleEvent(41, cosmic_handle_event_tiling_state, &word(cosmic_tiling_enabled));
    try std.testing.expect(t.tiling(test_output) == null);
}

test "#929 removed objects are destroyed and forgotten" {
    var t = testTracker();
    const ws = t.handleEvent(0xff000002, workspace_event_removed, &.{});
    try std.testing.expectEqual(Destroy{ .id = 40, .opcode = cosmic_handle_request_destroy }, ws.destroy[0]);
    try std.testing.expectEqual(Destroy{ .id = 0xff000002, .opcode = workspace_request_destroy }, ws.destroy[1]);
    try std.testing.expect(!t.owns(0xff000002));
    try std.testing.expect(!t.owns(40));
    try std.testing.expect(t.tiling(test_output) == null);

    const group = t.handleEvent(0xff000001, group_event_removed, &.{});
    try std.testing.expectEqual(Destroy{ .id = 0xff000001, .opcode = group_request_destroy }, group.destroy[0]);
    try std.testing.expect(!t.owns(0xff000001));

    // 서버가 같은 id 를 다시 쓴다.
    _ = t.handleEvent(test_manager, manager_event_workspace_group, &word(0xff000001));
    try std.testing.expect(t.owns(0xff000001));

    _ = t.handleEvent(test_manager, manager_event_finished, &.{});
    try std.testing.expect(!t.bound());
}

test "#929 an output leaving its group makes the answer unknown" {
    var t = testTracker();
    _ = t.handleEvent(0xff000001, group_event_output_leave, &word(test_output));
    try std.testing.expect(t.tiling(test_output) == null);
    _ = t.handleEvent(0xff000001, group_event_output_enter, &word(test_output));
    try std.testing.expectEqual(@as(?bool, false), t.tiling(test_output));
}

test "#929 a full table answers unknown" {
    var t = testTracker();
    var id: u32 = 0xff000100;
    while (id < 0xff000100 + max_workspaces) : (id += 1) _ = t.handleEvent(test_manager, manager_event_workspace, &word(id));
    try std.testing.expect(t.overflowed);
    try std.testing.expect(t.tiling(test_output) == null);
}

test "#929 short payloads change nothing" {
    var t = testTracker();
    try std.testing.expect(!t.handleEvent(0xff000002, workspace_event_state, &.{ 1, 0 }).changed);
    try std.testing.expect(!t.handleEvent(40, cosmic_handle_event_tiling_state, &.{}).changed);
    try std.testing.expectEqual(@as(?bool, false), t.tiling(test_output));
}
