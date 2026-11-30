//! Zig declarations for the handful of stb entry points the CLI calls
//! (`vendor/stb/stb_image.h`, `vendor/stb/stb_image_write.h`; the
//! implementation is compiled by build.zig's `wireStb`).
//!
//! Zig 0.17 removed `@cImport`. The replacement for translating a whole
//! header is the external translate-c package, which would add a network
//! dependency and a C-translator build to a CLI that needs seven functions
//! from a vendored, pinned header. They are declared by hand instead, with
//! the exact types `@cImport` produced, so call sites are unchanged.
//!
//! `vendor/stb/stb_image_impl.c` restates each prototype below as a C
//! assignment, so a vendored-header bump that changes one of them fails the
//! build there; keep the two in step.

pub const stbi_uc = u8;

/// `typedef void stbi_write_func(void *context, void *data, int size);`
pub const stbi_write_func = fn (context: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void;

pub extern fn stbi_load_from_memory(
    buffer: [*c]const stbi_uc,
    len: c_int,
    x: [*c]c_int,
    y: [*c]c_int,
    channels_in_file: [*c]c_int,
    desired_channels: c_int,
) [*c]stbi_uc;

pub extern fn stbi_image_free(retval_from_stbi_load: ?*anyopaque) void;

pub extern fn stbi_write_png_to_func(
    func: ?*const stbi_write_func,
    context: ?*anyopaque,
    w: c_int,
    h: c_int,
    comp: c_int,
    data: ?*const anyopaque,
    stride_in_bytes: c_int,
) c_int;

pub extern fn stbi_write_bmp_to_func(
    func: ?*const stbi_write_func,
    context: ?*anyopaque,
    w: c_int,
    h: c_int,
    comp: c_int,
    data: ?*const anyopaque,
) c_int;

pub extern fn stbi_write_tga_to_func(
    func: ?*const stbi_write_func,
    context: ?*anyopaque,
    w: c_int,
    h: c_int,
    comp: c_int,
    data: ?*const anyopaque,
) c_int;

pub extern fn stbi_write_jpg_to_func(
    func: ?*const stbi_write_func,
    context: ?*anyopaque,
    w: c_int,
    h: c_int,
    comp: c_int,
    data: ?*const anyopaque,
    quality: c_int,
) c_int;
