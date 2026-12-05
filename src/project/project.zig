const std = @import("std");
const zimp = @import("zimp");

const scene = zimp.scene;

const Project = @This();

manifest: zimp.ProjectManifest,
root_dir: std.Io.Dir,
/// Where the asset manager loads cooked assets from: the loose cooked
/// directory (editor and dev) or the project's `asset_pack` (shipping).
asset_source: zimp.runtime.AssetStore.Source = .loose,

/// Recooks loose assets as sources change, with the default watcher options
/// (shader tools searched for on PATH).
pub fn watchAssets(self: *const Project, allocator: std.mem.Allocator, io: std.Io) !*zimp.WatchHandle {
    return self.watchAssetsWithOptions(allocator, io, .{});
}

/// `watchAssets` with explicit options, such as the shader tools every cook
/// spawns. The handle copies what it keeps, so `options` may be freed once
/// this returns.
pub fn watchAssetsWithOptions(
    self: *const Project,
    allocator: std.mem.Allocator,
    io: std.Io,
    options: zimp.WatchOptions,
) !*zimp.WatchHandle {
    return zimp.WatchHandle.start(
        allocator,
        io,
        &self.manifest,
        self.root_dir,
        options,
        .{},
    );
}

pub fn stopWatchingAssets(_: *Project, handle: *zimp.WatchHandle) void {
    handle.stop();
}

pub fn deinit(self: *Project, allocator: std.mem.Allocator, io: std.Io) void {
    self.manifest.deinit(allocator);
    self.root_dir.close(io);
}

pub fn loadScene(self: *const Project, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !zimp.scene.SceneDocument {
    return try zimp.scene.SceneDocument.load(allocator, io, self.root_dir, path, .{
        .expected_project_id = self.manifest.project_id,
    });
}

pub fn saveScene(self: *const Project, allocator: std.mem.Allocator, io: std.Io, path: []const u8, document: *const zimp.scene.SceneDocument) !void {
    try document.write(allocator, io, self.root_dir, path, .{
        .project_id = self.manifest.project_id,
        .format = .json,
    });
}

pub fn loadDefaultScene(self: *const Project, allocator: std.mem.Allocator, io: std.Io) !zimp.scene.SceneDocument {
    const path = self.manifest.default_scene orelse return error.DefaultSceneNotFound;
    return self.loadScene(allocator, io, path);
}

const testing = std.testing;

fn testManifest(default_scene: ?[]const u8) zimp.ProjectManifest {
    return .{
        .name = "Test Project",
        .project_id = .parseComptime("bf5a424f-e93e-4977-9a7a-0c522318dfdc"),
        .default_scene = default_scene,
    };
}

test "loadScene decodes a JSON-encoded scene document from disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var document = try scene.SceneDocument.init(
        testing.allocator,
        .parseComptime("11111111-1111-4111-8111-111111111111"),
        .parseComptime("bf5a424f-e93e-4977-9a7a-0c522318dfdc"),
        "Test Scene",
    );
    defer document.deinit();

    const bytes = try scene.json_codec.encodeAlloc(testing.allocator, &document);
    defer testing.allocator.free(bytes);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "scene.json", .data = bytes });

    var project = Project{ .manifest = testManifest("scene.json"), .root_dir = tmp.dir };

    var loaded = try project.loadScene(testing.allocator, testing.io, "scene.json");
    defer loaded.deinit();

    try testing.expectEqualStrings("Test Scene", loaded.name);
    try testing.expect(loaded.scene_id.eql(.parseComptime("11111111-1111-4111-8111-111111111111")));
}

test "loadDefaultScene loads the manifest's configured default scene" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var document = try scene.SceneDocument.init(
        testing.allocator,
        .parseComptime("22222222-2222-4222-8222-222222222222"),
        .parseComptime("bf5a424f-e93e-4977-9a7a-0c522318dfdc"),
        "Default Scene",
    );
    defer document.deinit();

    const bytes = try scene.json_codec.encodeAlloc(testing.allocator, &document);
    defer testing.allocator.free(bytes);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "default.json", .data = bytes });

    var project = Project{ .manifest = testManifest("default.json"), .root_dir = tmp.dir };

    var loaded = try project.loadDefaultScene(testing.allocator, testing.io);
    defer loaded.deinit();

    try testing.expectEqualStrings("Default Scene", loaded.name);
}

test "loadDefaultScene fails when the manifest has no default scene" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var project = Project{ .manifest = testManifest(null), .root_dir = tmp.dir };

    try testing.expectError(
        error.DefaultSceneNotFound,
        project.loadDefaultScene(testing.allocator, testing.io),
    );
}

test "watchAssetsWithOptions gives the watcher's cooks the configured shader tools" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "assets");

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const slangc = try std.fs.path.join(testing.allocator, &.{ root, "sdk", "slangc" });
    defer testing.allocator.free(slangc);

    var project = Project{ .manifest = testManifest(null), .root_dir = tmp.dir };

    // The handle copies the tools, so these strings may die after the call.
    var tools = try zimp.ShaderToolchain.resolve(testing.allocator, testing.io, .{
        .environment = .{ .slangc = slangc },
    });
    const handle = project.watchAssetsWithOptions(testing.allocator, testing.io, .{ .tools = tools }) catch |err| {
        tools.deinit(testing.allocator);
        return err;
    };
    defer project.stopWatchingAssets(handle);
    tools.deinit(testing.allocator);

    try handle.waitForInitialCook();
    try testing.expectEqualStrings(slangc, handle.watcher.ctx.tools.slangc.path);
    try testing.expectEqual(.environment, handle.watcher.ctx.tools.slangc.source);
    try testing.expectEqualStrings("spirv-cross", handle.watcher.ctx.tools.spirv_cross.path);
}

test "watchAssets searches PATH for the shader tools" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "assets");

    var project = Project{ .manifest = testManifest(null), .root_dir = tmp.dir };
    const handle = try project.watchAssets(testing.allocator, testing.io);
    defer project.stopWatchingAssets(handle);

    try handle.waitForInitialCook();
    try testing.expectEqualStrings("slangc", handle.watcher.ctx.tools.slangc.path);
    try testing.expectEqual(.default, handle.watcher.ctx.tools.slangc.source);
}
