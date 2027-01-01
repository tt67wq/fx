const std = @import("std");
const input_action = @import("../../core/input/input_action.zig");

test "kitty-protocol Ctrl+C decodes to byte 3" {
    const input_runtime = @import("../input/runtime.zig");
    var stage: u8 = 1;
    var param: u16 = 0;
    var param2: u16 = 0;

    try std.testing.expectEqual(@as(?input_action.Action, null), input_runtime.consumeInputEscapeByte(&stage, &param, &param2, '['));
    try std.testing.expectEqual(@as(?input_action.Action, null), input_runtime.consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?input_action.Action, null), input_runtime.consumeInputEscapeByte(&stage, &param, &param2, '9'));
    try std.testing.expectEqual(@as(?input_action.Action, null), input_runtime.consumeInputEscapeByte(&stage, &param, &param2, ';'));
    try std.testing.expectEqual(@as(?input_action.Action, null), input_runtime.consumeInputEscapeByte(&stage, &param, &param2, '5'));

    const action = input_runtime.consumeInputEscapeByte(&stage, &param, &param2, 'u');
    switch (action.?) {
        .remapped_byte => |b| try std.testing.expectEqual(@as(u8, 3), b),
        else => return error.TestExpectedRemappedByte,
    }
}
