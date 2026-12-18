const std = @import("std");
const runtime = @import("runtime");
const shaders = @import("shaders");

const base = runtime.base;

const Allocator = std.mem.Allocator;
const DebugDraws = @This();

const AABBPC = extern struct {
    vp: base.zmath.Mat,
    transform: base.zmath.Mat,
    aabb: [6]f32,
    color: [4]f32,
};

aabb_mod: base.ShaderModule,
aabb_pipeline: base.GraphicsPipeline,

pub fn init(ctx: base.Ctx.Query(&.{ .device, .render_extent, .render_format })) !DebugDraws {
    const aabb_spirv = shaders.get(.debug_aabb);
    var aabb_mod = try base.ShaderModule.init(.from(ctx), aabb_spirv);
    errdefer aabb_mod.deinit(.from(ctx));

    var aabb_pipeline = try base.GraphicsPipeline.init(.from(ctx), .{
        .fragment = aabb_mod,
        .vertex = aabb_mod,
        .push_constant_size = @intCast(@sizeOf(AABBPC)),
        .topology = .line_list,
        .color_attachments = &.{
            base.GraphicsPipeline.ColorAttachment{
                .format = ctx.view.render_format,
            },
        },
        .depth_format = base.Ctx.depth_texture,
    });
    errdefer aabb_pipeline.deinit(.from(ctx));
    aabb_pipeline.cull_mode = .{};
    aabb_pipeline.line_width = 1.0;
    aabb_pipeline.depth_test_enable = .true;
    aabb_pipeline.depth_compare_op = .less;
    aabb_pipeline.depth_write_enable = .true;

    return .{
        .aabb_mod = aabb_mod,
        .aabb_pipeline = aabb_pipeline,
    };
}

pub fn deinit(self: *DebugDraws, ctx: base.Ctx.Query(&.{.device})) void {
    self.aabb_pipeline.deinit(.from(ctx));
    self.aabb_mod.deinit(.from(ctx));
}

pub const RenderGraphDrawer = struct {
    alloc: Allocator,
    rg: *base.RenderGraph,

    aabb_pass: base.RenderGraph.GraphicsPassHandle,

    pub fn init(alloc: Allocator, debug_draws: *const DebugDraws, rg: *base.RenderGraph, render_target: base.RenderGraph.ImageRef, render_target_view: base.vk.ImageView, render_extent: base.vk.Extent2D, depth_image: base.RenderGraph.ImageRef, depth_view: base.vk.ImageView) !RenderGraphDrawer {
        const aabb_pass = try rg.addGraphicsPass(.{
            .pipeline = &debug_draws.aabb_pipeline,
            .color_attachments = &.{.{
                .image = render_target,
                .view = render_target_view,
                .load_op = .load,
                .store_op = .store,
            }},
            .depth_attachment = .{
                .image = depth_image,
                .view = depth_view,
                .load_op = .load,
            },
            .render_area = .{
                .offset = .{ .x = 0, .y = 0 },
                .extent = render_extent,
            }
        });

        return .{
            .alloc = alloc,
            .rg = rg,
            .aabb_pass = aabb_pass,
        };
    }

    pub fn drawAABB(self: *RenderGraphDrawer, aabb: base.AABB, color: [4]f32, transform: base.zmath.Mat, vp: base.zmath.Mat) !void {
        const pc = try self.alloc.create(AABBPC);
        errdefer self.alloc.destroy(pc);

        pc.vp = vp;
        pc.transform = transform;
        pc.aabb = aabb.toStableLayout();
        pc.color = color;

        try self.aabb_pass.draw(.{
            .push_constant = std.mem.asBytes(pc),
            .vertex_count = 24,
        });
    }
};
