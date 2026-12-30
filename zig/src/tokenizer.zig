const std = @import("std");
const builtin = @import("builtin");
const dict_mod = @import("dictionary.zig");

const Allocator = std.mem.Allocator;

pub const unknown_word_base: u32 = 1 << 31;
pub const unknown_word_id: u32 = std.math.maxInt(u32);
/// Which of 64 nodes a collection keeps, and the new index of the first.
const KeptNodes = struct {
    bits: u64,
    first: u32,
};
/// Nodes added to the full lattice between two collections (see
/// `Worker.collectNodes`).
const default_collect_interval = 1024;
const invalid_node: u32 = std.math.maxInt(u32);
const invalid_count_node: u32 = std.math.maxInt(u32);
const max_cached_unknown_boundaries: usize = 8;

/// One token of the best path. The layout is C-compatible and part of the
/// FFI contract: bindings read the worker's token array in place (see
/// `delarocha_tokenize_tokens` in ffi.zig), so field order and types must stay in
/// sync with `RawToken` in bindings/rust/src/lib.rs.
pub const Token = extern struct {
    start: usize,
    end: usize,
    feature_ptr: [*]const u8,
    feature_len: usize,
    word_id: u32,
    total_cost: i32,

    pub fn isUnknown(self: Token) bool {
        return self.word_id >= unknown_word_base;
    }

    /// The token's feature bytes (empty until features are resolved for
    /// tokens produced by `Worker.tokenizeDeferred`).
    pub fn feature(self: Token) []const u8 {
        return self.feature_ptr[0..self.feature_len];
    }

    pub fn setFeature(self: *Token, bytes: []const u8) void {
        self.feature_ptr = bytes.ptr;
        self.feature_len = bytes.len;
    }
};

comptime {
    // FFI layout contract (mirrored by `RawToken` on the Rust side).
    const word = @sizeOf(usize);
    std.debug.assert(@offsetOf(Token, "start") == 0);
    std.debug.assert(@offsetOf(Token, "end") == word);
    std.debug.assert(@offsetOf(Token, "feature_ptr") == 2 * word);
    std.debug.assert(@offsetOf(Token, "feature_len") == 3 * word);
    std.debug.assert(@offsetOf(Token, "word_id") == 4 * word);
    std.debug.assert(@offsetOf(Token, "total_cost") == 4 * word + 4);
    std.debug.assert(@sizeOf(Token) == 4 * word + 8);
    std.debug.assert(@alignOf(Token) == @alignOf(usize));
}

const Node = struct {
    word_id: u32,
    // Full-token lattice nodes are transient and can become numerous on long
    // documents. Keep byte offsets and linked-list indexes at 32 bits while
    // widening back to usize only when producing public Token values. A node's
    // start offset is not stored: it always equals `end` of its best
    // predecessor (`prev_node`), which backtrace reads anyway.
    end: u32,
    right_id: u16,
    min_cost: i32,
    prev_node: u32,
    next_end: u32,

    fn bos() Node {
        return .{
            .word_id = unknown_word_id,
            .end = 0,
            .right_id = 0,
            .min_cost = 0,
            .prev_node = invalid_node,
            .next_end = invalid_node,
        };
    }
};

const CountNode = struct {
    right_id: u16,
    min_cost: i32,
    token_count: u32,
    next_end: u32,

    fn bos() CountNode {
        return .{
            .right_id = 0,
            .min_cost = 0,
            .token_count = 0,
            .next_end = invalid_count_node,
        };
    }
};

const GroupCache = struct {
    cursor: usize,
    end: usize,
    remaining: usize,
    category_ids: []const usize,
};

const Candidate = struct {
    word_id: u32,
    left_id: u16,
    right_id: u16,
    word_cost: i32,
};

/// What the predecessor search reads of a lattice node, packed so the nodes
/// ending at one position can be scanned as an array (see `gatherPreds`).
const Pred = struct {
    min_cost: i32,
    right_id: u32,
    index: u32,
};

const BestPath = struct {
    index: u32,
    cost: i32,
};

pub const Tokenizer = struct {
    allocator: Allocator,
    dictionary: dict_mod.Dictionary,
    max_grouping_len: ?usize = null,
    /// Compact-dictionary features decoded so far, shared by the workers
    /// this tokenizer creates (see `SharedFeatures`).
    shared_features: SharedFeatures = .{},

    pub fn initMinimalFile(allocator: Allocator, dict_path: []const u8) !Tokenizer {
        return .{ .allocator = allocator, .dictionary = try dict_mod.Dictionary.fromMinimalFile(allocator, dict_path) };
    }

    pub fn initRawFiles(allocator: Allocator, lex_path: []const u8, matrix_path: []const u8, char_path: []const u8, unk_path: []const u8) !Tokenizer {
        return .{
            .allocator = allocator,
            .dictionary = try dict_mod.Dictionary.fromRawFiles(allocator, lex_path, matrix_path, char_path, unk_path),
        };
    }

    /// Memory-maps the dictionary file where supported (see
    /// `Dictionary.fromBinaryFile`); the mapping lives until `deinit`.
    pub fn initBinaryFile(allocator: Allocator, dict_path: []const u8) !Tokenizer {
        return .{ .allocator = allocator, .dictionary = try dict_mod.Dictionary.fromBinaryFile(allocator, dict_path) };
    }

    /// Reads and copies the dictionary file; nothing refers to it afterwards.
    pub fn initBinaryFileCopy(allocator: Allocator, dict_path: []const u8) !Tokenizer {
        return .{ .allocator = allocator, .dictionary = try dict_mod.Dictionary.fromBinaryFileCopy(allocator, dict_path) };
    }

    pub fn deinit(self: *Tokenizer) void {
        self.shared_features.deinit(self.allocator);
        self.dictionary.deinit();
    }

    /// Workers decode compact features into the tokenizer-wide
    /// `shared_features`, so the tokenizer must stay at this address and
    /// outlive them (as it already must for the dictionary they borrow).
    pub fn createWorker(self: *Tokenizer, allocator: Allocator) Worker {
        var worker = Worker.init(allocator, &self.dictionary, self.max_grouping_len);
        if (self.dictionary.features_compact) worker.shared_features = .{ .table = &self.shared_features, .allocator = self.allocator };
        return worker;
    }

    /// Caps the arena bytes of `shared_features` (default
    /// `SharedFeatures.default_byte_limit`). Words first seen after the cap
    /// is reached are decoded into the workers' own decode caches; 0
    /// disables sharing for words not shared yet. Already shared features
    /// stay until `deinit`. Must not race with tokenization on this
    /// tokenizer's workers.
    pub fn setSharedFeatureLimit(self: *Tokenizer, limit: usize) void {
        self.shared_features.byte_limit = limit;
        self.shared_features.full.store(self.shared_features.arena_bytes >= limit, .release);
    }

    /// Bytes held by `shared_features` (arena chunks and the index).
    pub fn sharedFeatureBytes(self: *const Tokenizer) usize {
        return self.shared_features.retainedBytes();
    }
};

/// Compact-dictionary features decoded so far, indexed by word id and shared
/// by every worker of a `Tokenizer`, so each distinct word is decoded once
/// per tokenizer instead of once per worker (and again after every restart
/// of a worker's bounded cache). Token features borrow it until the
/// tokenizer is freed.
///
/// Lookups take no lock: the index (one atomic u32 per word id, allocated on
/// the first insert) has each entry set once, from 0 to its record offset,
/// with release ordering after the record is written, and records are
/// appended to fixed-size arena chunks that never move. Inserting, once per
/// word, takes a spin lock. Arena memory grows only with the words actually
/// seen and is capped by `byte_limit`; beyond it workers fall back to their
/// own decode cache.
pub const SharedFeatures = struct {
    /// Arena bytes allowed (whole chunks of decoded features with 4-byte
    /// headers), at most `max_chunks * chunk_size` (256 MiB).
    byte_limit: usize = default_byte_limit,
    // Entry per word id (0: not shared yet), allocated in one block on the
    // first insert: one allocation instead of many small ones, which with a
    // page allocator cost a system call each.
    index: std.atomic.Value(?[*]std.atomic.Value(u32)) = .init(null),
    index_len: usize = 0,
    // Arena chunks; a record never straddles two. Written under the lock
    // before any entry refers to them.
    chunks: [max_chunks]?[*]align(header_len) u8 = @splat(null),
    chunk_count: usize = 0,
    chunk_used: usize = chunk_size,
    arena_bytes: usize = 0,
    // Set once the arena reached `byte_limit` (or an allocation failed), so
    // misses skip the lock and use the worker cache.
    full: std.atomic.Value(bool) = .init(false),
    locked: std.atomic.Value(bool) = .init(false),

    /// Large enough for every feature of IPADIC (about 392k entries,
    /// 31.7 MiB decoded with headers) while bounding larger
    /// dictionaries.
    pub const default_byte_limit: usize = 40 << 20;
    const chunk_bits = 18;
    pub const chunk_size: usize = 1 << chunk_bits;
    const max_chunks = 1024;
    const header_len = 4;

    comptime {
        // The largest op-decoded feature plus its header fits one chunk.
        std.debug.assert(header_len + dict_mod.feature_codec.max_decoded_len <= chunk_size);
    }

    fn deinit(self: *SharedFeatures, allocator: Allocator) void {
        if (self.index.load(.acquire)) |index| allocator.free(index[0..self.index_len]);
        for (self.chunks[0..self.chunk_count]) |chunk| allocator.free(@as([]align(header_len) u8, chunk.?[0..chunk_size]));
        self.* = .{ .byte_limit = self.byte_limit };
    }

    fn retainedBytes(self: *const SharedFeatures) usize {
        return self.arena_bytes + self.index_len * @sizeOf(u32);
    }

    /// The shared feature of `word_id`, if some worker stored it already.
    inline fn get(self: *const SharedFeatures, word_id: u32) ?[]const u8 {
        const index = self.index.load(.acquire) orelse return null;
        if (word_id >= self.index_len) return null;
        const entry = index[word_id].load(.acquire);
        if (entry == 0) return null;
        return self.record(entry);
    }

    inline fn record(self: *const SharedFeatures, entry: u32) []const u8 {
        const offset = @as(usize, entry - 1) * header_len;
        const at = self.chunks[offset >> chunk_bits].? + (offset & (chunk_size - 1));
        const len = std.mem.readInt(u32, at[0..header_len], .little);
        return (at + header_len)[0..len];
    }

    const Decoded = union(enum) {
        /// Stored in the table now (`decoded`) or by an earlier call.
        shared: struct { bytes: []const u8, decoded: bool },
        /// A raw record of the dictionary, which is not copied.
        borrowed: []const u8,
        /// The table is full; use the worker cache.
        full,
    };

    /// Decodes the feature of `word_id` (one of `dictionary`'s words, whose
    /// surface is `surface`) straight into the arena and shares it, unless
    /// another worker did so first. Decoding holds the insert lock, which
    /// saves copying the feature out of a scratch buffer and costs the
    /// other workers at most one decode (about 50 ns) of waiting.
    fn decode(self: *SharedFeatures, allocator: Allocator, dictionary: *const dict_mod.Dictionary, word_id: u32, surface: []const u8) Decoded {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        defer self.locked.store(false, .release);
        if (self.full.load(.monotonic)) return .full;
        const slot = self.entrySlot(allocator, dictionary.entry_feature_offsets.len -| 1, word_id) orelse return self.markFull();
        const existing = slot.load(.monotonic);
        if (existing != 0) return .{ .shared = .{ .bytes = self.record(existing), .decoded = false } };

        // At most two attempts: in the current chunk, then in a fresh one
        // when the rest of the current chunk is too short. The decoder
        // writes into the free chunk tail through a list that cannot grow.
        var fresh = self.chunk_used + header_len >= chunk_size;
        while (true) {
            if (fresh and !self.addChunk(allocator)) return self.markFull();
            const at = self.chunks[self.chunk_count - 1].? + self.chunk_used;
            var out: std.ArrayList(u8) = .{ .items = (at + header_len)[0..0], .capacity = chunk_size - self.chunk_used - header_len };
            const decoded = dictionary.decodeEntryFeature(no_growth_allocator, word_id, surface, &out) catch {
                if (self.chunk_used == 0) return self.markFull();
                fresh = true;
                continue;
            };
            switch (decoded) {
                .borrowed => |bytes| return .{ .borrowed = bytes },
                .appended => |len| {
                    std.debug.assert(out.items.ptr == at + header_len);
                    std.mem.writeInt(u32, at[0..header_len], @intCast(len), .little);
                    const offset = (self.chunk_count - 1) * chunk_size + self.chunk_used;
                    self.chunk_used += std.mem.alignForward(usize, header_len + len, header_len);
                    slot.store(@intCast(offset / header_len + 1), .release);
                    return .{ .shared = .{ .bytes = (at + header_len)[0..len], .decoded = true } };
                },
            }
        }
    }

    fn addChunk(self: *SharedFeatures, allocator: Allocator) bool {
        if (self.chunk_count == max_chunks or self.arena_bytes + chunk_size > self.byte_limit) return false;
        const chunk = allocator.alignedAlloc(u8, .fromByteUnits(header_len), chunk_size) catch return false;
        self.chunks[self.chunk_count] = chunk.ptr;
        self.chunk_count += 1;
        self.chunk_used = 0;
        self.arena_bytes += chunk_size;
        return true;
    }

    fn markFull(self: *SharedFeatures) Decoded {
        self.full.store(true, .release);
        return .full;
    }

    /// The index entry of `word_id`, allocating the index on first use.
    /// Called with the insert lock held.
    fn entrySlot(self: *SharedFeatures, allocator: Allocator, entry_count: usize, word_id: u32) ?*std.atomic.Value(u32) {
        const index = self.index.load(.monotonic) orelse index: {
            const entries = allocator.alloc(std.atomic.Value(u32), entry_count) catch return null;
            // Fresh page-allocator memory (an anonymous mapping) is already
            // zero; not clearing it keeps the untouched part of the index
            // (most of it for typical text) from becoming resident.
            const zeroed = comptime !builtin.target.cpu.arch.isWasm();
            if (!(zeroed and allocator.vtable == std.heap.page_allocator.vtable)) @memset(entries, .init(0));
            self.index_len = entry_count;
            self.index.store(entries.ptr, .release);
            break :index entries.ptr;
        };
        if (word_id >= self.index_len) return null;
        return &index[word_id];
    }
};

const FeatureSpan = struct { start: u32, len: u32 };

/// Refuses every allocation: lets the decoder write into a fixed buffer (an
/// `ArrayList` over free arena space) and report `OutOfMemory` when the
/// buffer is too short instead of reallocating it.
const no_growth_allocator: Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = Allocator.noAlloc,
    .resize = Allocator.noResize,
    .remap = Allocator.noRemap,
    .free = Allocator.noFree,
} };

/// A worker's handle on its tokenizer's `SharedFeatures`.
const SharedFeaturesRef = struct {
    table: *SharedFeatures,
    // The tokenizer's allocator, which owns the shared table's memory.
    allocator: Allocator,
};

/// Whether workers count compact-feature decode cache events in
/// `Worker.feature_stats`. Enabled in tests, and in programs whose root
/// source file declares `pub const delarocha_collect_feature_stats = true;`
/// (benchmarks). Otherwise the counters are `void` and cost nothing.
pub const collect_feature_stats = builtin.is_test or
    (@hasDecl(@import("root"), "delarocha_collect_feature_stats") and @import("root").delarocha_collect_feature_stats);

/// Compact-feature decode counters (see `collect_feature_stats`).
pub const FeatureStats = struct {
    /// Tokens whose feature came from the decode cache.
    hits: u64 = 0,
    /// Tokens whose feature was decoded from the dictionary record.
    misses: u64 = 0,
    /// Bytes appended to the decode cache by misses.
    decoded_bytes: u64 = 0,
    /// Times the decode cache was emptied while it held entries.
    restarts: u64 = 0,
};

/// Per-worker memo of decoded compact features keyed by word id. Text repeats
/// words heavily, so most tokens reuse an earlier decode instead of reading
/// the dictionary record. Entries refer to `bytes` by offset, so growing the
/// buffer never invalidates them; the whole cache restarts at the next fill
/// once it holds more than `byte_limit` bytes, bounding its memory.
const FeatureCache = struct {
    bytes: std.ArrayList(u8) = .empty,
    slots: []Slot = &.{},
    len: usize = 0,
    shift: u5 = 0,
    // Set by the worker's capacity trimming when `bytes` is still borrowed by
    // tokens: the next fill frees it instead of reusing it.
    release_on_next_fill: bool = false,
    // Whether `bytes` was reallocated during the current fill.
    moved: bool = false,
    // Decoded bytes kept before the cache restarts at the next fill.
    byte_limit: usize = default_byte_limit,
    // Times entries were dropped (see `FeatureStats.restarts`).
    restarts: if (collect_feature_stats) u64 else void = if (collect_feature_stats) 0 else {},

    const Slot = struct { key: u32, span: FeatureSpan };
    const empty_key: u32 = std.math.maxInt(u32);
    pub const default_byte_limit: usize = 1 << 20;
    const initial_bits: u5 = 10;

    fn deinit(self: *FeatureCache, allocator: Allocator) void {
        self.bytes.deinit(allocator);
        allocator.free(self.slots);
        self.* = .{ .byte_limit = self.byte_limit };
    }

    fn startFill(self: *FeatureCache, allocator: Allocator) void {
        if (self.release_on_next_fill) {
            self.release_on_next_fill = false;
            self.freeBytes(allocator);
            return;
        }
        if (self.bytes.items.len <= self.byte_limit) return;
        self.countRestart();
        self.bytes.clearRetainingCapacity();
        for (self.slots) |*entry| entry.key = empty_key;
        self.len = 0;
    }

    inline fn countRestart(self: *FeatureCache) void {
        if (collect_feature_stats and self.len != 0) self.restarts += 1;
    }

    /// Frees the decoded bytes; the index refers to them, so it is emptied.
    fn freeBytes(self: *FeatureCache, allocator: Allocator) void {
        self.countRestart();
        self.bytes.clearAndFree(allocator);
        for (self.slots) |*entry| entry.key = empty_key;
        self.len = 0;
    }

    /// Frees the index. Decoded bytes stay valid for tokens borrowing them
    /// but are no longer reachable, so the next fill starts over.
    fn freeIndex(self: *FeatureCache, allocator: Allocator) void {
        self.countRestart();
        allocator.free(self.slots);
        self.slots = &.{};
        self.len = 0;
        self.shift = 0;
        self.release_on_next_fill = self.release_on_next_fill or self.bytes.capacity != 0;
    }

    inline fn slot(self: *const FeatureCache, key: u32) usize {
        return @as(u32, key *% 0x9e3779b1) >> self.shift;
    }

    inline fn get(self: *const FeatureCache, key: u32) ?FeatureSpan {
        if (self.slots.len == 0) return null;
        const mask = self.slots.len - 1;
        var index = self.slot(key);
        while (true) : (index = (index + 1) & mask) {
            const entry = self.slots[index];
            if (entry.key == key) return entry.span;
            if (entry.key == empty_key) return null;
        }
    }

    fn put(self: *FeatureCache, allocator: Allocator, key: u32, span: FeatureSpan) Allocator.Error!void {
        if ((self.len + 1) * 2 > self.slots.len) try self.grow(allocator);
        self.insert(key, span);
        self.len += 1;
    }

    fn insert(self: *FeatureCache, key: u32, span: FeatureSpan) void {
        const mask = self.slots.len - 1;
        var index = self.slot(key);
        while (self.slots[index].key != empty_key) index = (index + 1) & mask;
        self.slots[index] = .{ .key = key, .span = span };
    }

    fn grow(self: *FeatureCache, allocator: Allocator) Allocator.Error!void {
        const bits: u5 = if (self.slots.len == 0) initial_bits else @intCast(std.math.log2_int(usize, self.slots.len) + 1);
        const slots = try allocator.alloc(Slot, @as(usize, 1) << bits);
        for (slots) |*entry| entry.key = empty_key;
        const old_slots = self.slots;
        self.slots = slots;
        self.shift = @intCast(32 - @as(u6, bits));
        for (old_slots) |entry| {
            if (entry.key != empty_key) self.insert(entry.key, entry.span);
        }
        allocator.free(old_slots);
    }
};

pub const Worker = struct {
    allocator: Allocator,
    dictionary: *const dict_mod.Dictionary,
    max_grouping_len: ?usize,
    nodes: std.ArrayList(Node),
    end_heads: std.ArrayList(u32),
    // Nodes ending at the position being extended, in list order, and the
    // best of them for the last left id searched there (see `gatherPreds`).
    preds: std.ArrayList(Pred) = .empty,
    // Nodes from `young_nodes` on have not been through `collectNodes`, which
    // runs once there are `collect_at` nodes and needs `kept_nodes`.
    young_nodes: u32 = 1,
    collect_at: usize = default_collect_interval,
    collect_interval: usize = default_collect_interval,
    kept_nodes: std.ArrayList(KeptNodes) = .empty,
    /// Cleared to keep the whole lattice (see `sampleConnectionIdWeights`).
    collect_enabled: bool = true,
    pred_left_id: u32 = no_left_id,
    pred_best: BestPath = undefined,
    // Nodes are recycled once their end position is done, since counting never
    // looks back.
    count_nodes: std.ArrayList(CountNode),
    count_free: u32 = invalid_count_node,
    // Last node of the list the latest predecessor search walked.
    count_tail: u32 = invalid_count_node,
    count_end_heads: std.ArrayList(u32),
    tokens: std.ArrayList(Token),
    group_cache: ?GroupCache,
    // Token features are filled in after the best path is known: eagerly by
    // `tokenize`, or on demand after `tokenizeDeferred` (see
    // `resolveFeatures`). Compact dictionary features are decoded into
    // `feature_cache`, which the tokens then borrow until the next call.
    feature_cache: FeatureCache = .{},
    feature_spans: std.ArrayList(FeatureSpan) = .empty,
    // Copy of the last deferred input; decoding compact features needs the
    // token surfaces after the caller's input may be gone.
    deferred_input: std.ArrayList(u8) = .empty,
    feature_state: std.atomic.Value(u8) = .init(features_resolved),
    /// Optional cap on the capacity the worker keeps between calls; see
    /// `setRetainedCapacityLimit`. `null` (the default) never trims.
    retained_capacity_limit: ?usize = null,
    /// The creating tokenizer's shared decoded features (compact
    /// dictionaries only; see `Tokenizer.createWorker`).
    shared_features: ?SharedFeaturesRef = null,
    /// Decode cache counters; `void` unless `collect_feature_stats`.
    feature_stats: if (collect_feature_stats) FeatureStats else void = if (collect_feature_stats) .{} else {},

    const features_resolved: u8 = 0;
    const features_pending: u8 = 1;
    const features_resolving: u8 = 2;
    // Outside the u16 range of real left ids.
    const no_left_id: u32 = std.math.maxInt(u32);
    const no_feature_span: u32 = std.math.maxInt(u32);

    pub fn init(allocator: Allocator, dictionary: *const dict_mod.Dictionary, max_grouping_len: ?usize) Worker {
        return .{
            .allocator = allocator,
            .dictionary = dictionary,
            .max_grouping_len = max_grouping_len,
            .nodes = .empty,
            .end_heads = .empty,
            .count_nodes = .empty,
            .count_end_heads = .empty,
            .tokens = .empty,
            .group_cache = null,
        };
    }

    /// Decode cache counters including restarts (tests and benchmarks; see
    /// `collect_feature_stats`).
    pub fn featureStats(self: *const Worker) FeatureStats {
        if (!collect_feature_stats) @compileError("feature stats are disabled; see collect_feature_stats");
        var stats = self.feature_stats;
        stats.restarts = self.feature_cache.restarts;
        return stats;
    }

    /// Sets how many decoded feature bytes the per-worker decode cache keeps
    /// before it restarts (default 1 MiB). Exposed for tests.
    pub fn setFeatureCacheByteLimit(self: *Worker, limit: usize) void {
        self.feature_cache.byte_limit = limit;
    }

    pub fn deinit(self: *Worker) void {
        self.end_heads.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.preds.deinit(self.allocator);
        self.kept_nodes.deinit(self.allocator);
        self.count_end_heads.deinit(self.allocator);
        self.count_nodes.deinit(self.allocator);
        self.tokens.deinit(self.allocator);
        self.feature_cache.deinit(self.allocator);
        self.feature_spans.deinit(self.allocator);
        self.deferred_input.deinit(self.allocator);
    }

    /// Tokenizes `input`. Token features borrow the dictionary or this
    /// worker and stay valid until the next call on this worker.
    pub fn tokenize(self: *Worker, input: []const u8) ![]const Token {
        self.feature_state.store(features_resolved, .monotonic);
        if (input.len == 0) {
            try self.reset(0);
            return self.tokens.items;
        }
        const best = try self.buildBestPath(input);
        try self.backtrace(input, best, true);
        if (self.retained_capacity_limit) |limit| if (self.retainedBytes() > limit) self.trimAfterCall(limit, true);
        return self.tokens.items;
    }

    /// Like `tokenize`, but token features are left empty until
    /// `resolveFeatures` is called, so callers that only need spans or word
    /// ids skip feature lookup and decoding. `input` may be freed afterwards.
    ///
    /// For both entry points, tokens are contiguous from 0 to `input.len`,
    /// and for UTF-8 `input` every span lies on character boundaries whatever
    /// the dictionary contains: lattice nodes only begin at character
    /// boundaries (`nextBoundary`), so a node ending inside a multi-byte
    /// sequence has no successor and never reaches the best path. The Rust
    /// token views rely on this.
    pub fn tokenizeDeferred(self: *Worker, input: []const u8) ![]const Token {
        try self.tokenizeWithoutFeatures(input);
        if (self.tokens.items.len == 0) {
            self.feature_state.store(features_resolved, .monotonic);
            return self.tokens.items;
        }
        if (self.dictionary.features_compact) {
            self.deferred_input.clearRetainingCapacity();
            try self.deferred_input.appendSlice(self.allocator, input);
        }
        self.feature_state.store(features_pending, .release);
        if (self.retained_capacity_limit) |limit| if (self.retainedBytes() > limit) self.trimAfterCall(limit, true);
        return self.tokens.items;
    }

    /// Fills the features of the tokens from the last `tokenizeDeferred`
    /// call; a no-op when they are already filled. Concurrent calls on a
    /// worker that is otherwise not mutated are safe: one caller resolves and
    /// the others wait for it. On allocation failure the remaining features
    /// stay empty.
    pub fn resolveFeatures(self: *Worker) Allocator.Error!void {
        if (self.feature_state.load(.acquire) == features_resolved) return;
        if (self.feature_state.cmpxchgStrong(features_pending, features_resolving, .acquire, .acquire) != null) {
            while (self.feature_state.load(.acquire) != features_resolved) std.atomic.spinLoopHint();
            return;
        }
        defer self.feature_state.store(features_resolved, .release);
        // Tokens become borrowers of the decode cache below, and the input
        // copy is only needed until then.
        const result = self.fillFeatures(self.deferred_input.items);
        if (self.retained_capacity_limit) |limit| if (self.retainedBytes() > limit) self.trimAfterCall(limit, true);
        return result;
    }

    fn tokenizeWithoutFeatures(self: *Worker, input: []const u8) !void {
        if (input.len == 0) {
            try self.reset(0);
            return;
        }
        const best = try self.buildBestPath(input);
        try self.backtrace(input, best, false);
    }

    fn fillFeatures(self: *Worker, input: []const u8) Allocator.Error!void {
        const tokens = self.tokens.items;
        if (!self.dictionary.features_compact) {
            for (tokens) |*token| token.setFeature(self.featureFor(token.word_id));
            return;
        }
        try self.beginCompactFeatures(tokens.len);
        for (tokens, self.feature_spans.items) |*token, *span| try self.fillCompactFeature(input, token, span);
        self.endCompactFeatures();
    }

    /// Prepares decoding compact features for `count` tokens.
    fn beginCompactFeatures(self: *Worker, count: usize) Allocator.Error!void {
        self.feature_cache.startFill(self.allocator);
        self.feature_cache.moved = false;
        try self.feature_spans.resize(self.allocator, count);
    }

    /// Fills one token's feature from a compact dictionary: from the
    /// tokenizer's shared features when the word was decoded before (by any
    /// worker), otherwise by decoding it once.
    inline fn fillCompactFeature(self: *Worker, input: []const u8, token: *Token, span: *FeatureSpan) Allocator.Error!void {
        span.start = no_feature_span;
        const word_id = token.word_id;
        if (word_id >= (1 << 30)) {
            token.setFeature(self.featureFor(word_id));
            return;
        }
        if (self.shared_features) |shared| if (shared.table.get(word_id)) |bytes| {
            if (collect_feature_stats) self.feature_stats.hits += 1;
            token.setFeature(bytes);
            return;
        };
        return self.decodeCompactFeature(input, token, span);
    }

    /// Decodes a feature that is not shared yet into the shared table, or,
    /// without one (or once it is full), through the per-word worker cache.
    /// Tokens borrow the worker cache buffer directly and remember their
    /// offsets in `span` in case the buffer moves while it grows.
    noinline fn decodeCompactFeature(self: *Worker, input: []const u8, token: *Token, span: *FeatureSpan) Allocator.Error!void {
        const word_id = token.word_id;
        const surface = input[token.start..token.end];
        if (self.shared_features) |shared| if (!shared.table.full.load(.acquire)) {
            switch (shared.table.decode(shared.allocator, self.dictionary, word_id, surface)) {
                .shared => |result| {
                    if (collect_feature_stats) {
                        if (result.decoded) {
                            self.feature_stats.misses += 1;
                            self.feature_stats.decoded_bytes += result.bytes.len;
                        } else self.feature_stats.hits += 1;
                    }
                    token.setFeature(result.bytes);
                    return;
                },
                .borrowed => |bytes| {
                    if (collect_feature_stats) self.feature_stats.misses += 1;
                    token.setFeature(bytes);
                    return;
                },
                .full => {},
            }
        };
        const cache = &self.feature_cache;
        const hit = cache.get(word_id);
        if (collect_feature_stats) {
            if (hit != null) self.feature_stats.hits += 1 else self.feature_stats.misses += 1;
        }
        const cached = hit orelse decoded: {
            const before = cache.bytes.items.ptr;
            defer cache.moved = cache.moved or cache.bytes.items.ptr != before;
            switch (try self.dictionary.decodeEntryFeature(self.allocator, word_id, input[token.start..token.end], &cache.bytes)) {
                .borrowed => |bytes| {
                    token.setFeature(bytes);
                    return;
                },
                .appended => |len| {
                    if (collect_feature_stats) self.feature_stats.decoded_bytes += len;
                    const decoded: FeatureSpan = .{ .start = @intCast(cache.bytes.items.len - len), .len = @intCast(len) };
                    try cache.put(self.allocator, word_id, decoded);
                    break :decoded decoded;
                },
            }
        };
        span.* = cached;
        token.setFeature(cache.bytes.items.ptr[cached.start..][0..cached.len]);
    }

    /// Re-points token features at the cache buffer if it moved during the
    /// fill. Comparing only the start and end addresses would miss a buffer
    /// that moved away and was reallocated at its old address.
    fn endCompactFeatures(self: *Worker) void {
        const bytes = self.feature_cache.bytes.items;
        if (!self.feature_cache.moved) return;
        for (self.tokens.items, self.feature_spans.items) |*token, span| {
            if (span.start != no_feature_span) token.setFeature(bytes[span.start..][0..span.len]);
        }
    }

    pub fn tokenizeCount(self: *Worker, input: []const u8) !usize {
        if (input.len == 0) {
            try self.resetCount(0);
            return 0;
        }
        const best = try self.buildBestCountPath(input);
        const count = self.count_nodes.items[best].token_count;
        if (self.retained_capacity_limit) |limit| if (self.retainedBytes() > limit) self.trimAfterCall(limit, false);
        return count;
    }

    pub fn tokenizeCountAssumeValid(self: *Worker, input: []const u8) usize {
        // The Rust FFI passes valid UTF-8 `&str` slices and reuses a worker
        // whose buffers have already grown during warmup. Keeping this
        // unchecked path separate lets the exported count-only hot path avoid
        // carrying error formatting and error-return branches through every
        // benchmark iteration.
        if (input.len == 0) {
            self.resetCount(0) catch unreachable;
            return 0;
        }
        const best = self.buildBestCountPath(input) catch unreachable;
        const count = self.count_nodes.items[best].token_count;
        if (self.retained_capacity_limit) |limit| if (self.retainedBytes() > limit) self.trimAfterCall(limit, false);
        return count;
    }

    /// Bytes of buffer capacity the worker currently holds: the full and
    /// count-only lattices, the token buffer, and, for dictionaries with
    /// compact features, the deferred input copy and the worker's own decode
    /// cache (at most about 1 MiB of decoded features plus its index; used
    /// only without the tokenizer's `SharedFeatures` or once that is full,
    /// and not counting the shared table). Tokenizing grows these to
    /// fit the largest input seen so far (roughly 28 bytes per input byte for
    /// `tokenize` and 6 for `tokenizeCount` on IPADIC) and keeps them for
    /// reuse; see `shrinkTo` and `setRetainedCapacityLimit`.
    pub fn retainedBytes(self: *const Worker) usize {
        return self.nodes.capacity * @sizeOf(Node) +
            self.end_heads.capacity * @sizeOf(u32) +
            self.preds.capacity * @sizeOf(Pred) +
            self.kept_nodes.capacity * @sizeOf(KeptNodes) +
            self.count_nodes.capacity * @sizeOf(CountNode) +
            self.count_end_heads.capacity * @sizeOf(u32) +
            self.tokens.capacity * @sizeOf(Token) +
            self.featureStateBytes();
    }

    /// Capacity held for compact-dictionary features: the decode cache (bytes
    /// and index), the per-token offset scratch, and the deferred input copy.
    fn featureStateBytes(self: *const Worker) usize {
        return self.feature_cache.bytes.capacity +
            self.feature_cache.slots.len * @sizeOf(FeatureCache.Slot) +
            self.feature_spans.capacity * @sizeOf(FeatureSpan) +
            self.deferred_input.capacity;
    }

    /// Releases every retained buffer. Equivalent to `shrinkTo(0)`.
    pub fn shrink(self: *Worker) void {
        self.shrinkTo(0);
    }

    /// Frees retained buffers, largest first, until `retainedBytes()` is at
    /// most `max_bytes`. The token slice returned by the last `tokenize` call
    /// is invalidated. Later calls regrow the buffers on demand and produce
    /// the same results.
    pub fn shrinkTo(self: *Worker, max_bytes: usize) void {
        self.releaseLargestUntil(max_bytes, true);
    }

    /// Caps the capacity kept between calls. When set, a call that leaves
    /// more than `limit` bytes retained releases the lattice buffers (largest
    /// first) before returning, so one huge input does not pin its lattice for
    /// the worker lifetime. The token buffer backing a `tokenize` result is
    /// never freed by this; if it alone is over the limit it is shrunk to the
    /// result's length (and trimmed further once a later call replaces it).
    /// `null` disables the cap. Inputs below the limit never trim, so
    /// steady-state reuse on small inputs is unaffected.
    pub fn setRetainedCapacityLimit(self: *Worker, limit: ?usize) void {
        self.retained_capacity_limit = limit;
        if (limit) |max_bytes| self.trimAfterCall(max_bytes, true);
    }

    noinline fn trimAfterCall(self: *Worker, limit: usize, shrink_tokens: bool) void {
        self.releaseLargestUntil(limit, false);
        if (shrink_tokens and self.retainedBytes() > limit) {
            // The token buffer holds the result being returned: shrink it to
            // the result instead of freeing it.
            self.tokens.shrinkAndFree(self.allocator, self.tokens.items.len);
        }
    }

    fn releaseLargestUntil(self: *Worker, max_bytes: usize, include_tokens: bool) void {
        defer self.group_cache = null;
        // Unless the tokens are being released too, keep what the current
        // tokens still need: the decode cache they borrow once features are
        // filled, or the input copy that pending features are decoded from.
        const pending = self.feature_state.load(.acquire) == features_pending;
        const keep_cache_bytes = !include_tokens and !pending;
        const keep_deferred_input = !include_tokens and pending;
        while (self.retainedBytes() > max_bytes) {
            const sizes = [_]usize{
                self.nodes.capacity * @sizeOf(Node),
                self.end_heads.capacity * @sizeOf(u32),
                self.count_nodes.capacity * @sizeOf(CountNode),
                self.count_end_heads.capacity * @sizeOf(u32),
                if (include_tokens) self.tokens.capacity * @sizeOf(Token) else 0,
                if (keep_cache_bytes) 0 else self.feature_cache.bytes.capacity,
                self.feature_cache.slots.len * @sizeOf(FeatureCache.Slot),
                self.feature_spans.capacity * @sizeOf(FeatureSpan),
                if (keep_deferred_input) 0 else self.deferred_input.capacity,
                self.preds.capacity * @sizeOf(Pred),
                self.kept_nodes.capacity * @sizeOf(KeptNodes),
            };
            const largest = std.mem.indexOfMax(usize, &sizes);
            if (sizes[largest] == 0) break;
            switch (largest) {
                0 => self.nodes.clearAndFree(self.allocator),
                1 => self.end_heads.clearAndFree(self.allocator),
                2 => self.count_nodes.clearAndFree(self.allocator),
                3 => self.count_end_heads.clearAndFree(self.allocator),
                4 => self.tokens.clearAndFree(self.allocator),
                5, 8 => {
                    // Filled token features borrow the cache and pending ones
                    // need the input copy; when the buffer they depend on goes
                    // (only when tokens are released too), the already
                    // invalidated token slice is emptied with it.
                    const referenced = (largest == 5) != pending;
                    if (largest == 5) self.feature_cache.freeBytes(self.allocator) else self.deferred_input.clearAndFree(self.allocator);
                    if (referenced) {
                        self.tokens.clearRetainingCapacity();
                        self.feature_state.store(features_resolved, .release);
                    }
                },
                6 => self.feature_cache.freeIndex(self.allocator),
                7 => self.feature_spans.clearAndFree(self.allocator),
                9 => self.preds.clearAndFree(self.allocator),
                else => self.kept_nodes.clearAndFree(self.allocator),
            }
        }
        // Cache bytes the current tokens borrow cannot be freed now; restart
        // the cache (dropping its capacity) at the next fill instead.
        if (keep_cache_bytes and self.retainedBytes() > max_bytes) self.feature_cache.release_on_next_fill = true;
    }

    fn buildBestPath(self: *Worker, input: []const u8) !u32 {
        if (input.len > std.math.maxInt(u32)) return error.InputTooLarge;
        try self.reset(input.len);
        if (input.len == 0) return error.NoPath;

        try self.nodes.append(self.allocator, Node.bos());
        self.end_heads.items[0] = 0;

        var begin: usize = 0;
        while (begin < input.len) : (begin = nextBoundary(input, begin) orelse input.len) {
            if (self.end_heads.items[begin] == invalid_node) continue;
            if (self.nodes.items.len >= self.collect_at) try self.collectNodes(begin);
            try self.gatherPreds(begin);

            var emitted = false;
            if (self.dictionary.user_entries.len != 0) {
                try self.appendEntries(input, begin, self.dictionary.user_entries, 1 << 30, &emitted);
            }
            if (self.dictionary.trie_pair.len == 0) {
                try self.appendIndexedEntries(input, begin, &emitted);
            } else {
                try self.appendTrieEntries(input, begin, &emitted);
            }
            try self.appendUnknown(input, begin, emitted);
        }

        const best = try self.bestEndNode(input.len);
        return best;
    }

    fn buildBestCountPath(self: *Worker, input: []const u8) !u32 {
        try self.resetCount(input.len);
        if (input.len == 0) return error.NoPath;

        try self.appendCountNode(.bos());
        self.count_end_heads.items[0] = 0;

        var begin: usize = 0;
        while (begin < input.len) : (begin = nextBoundary(input, begin) orelse input.len) {
            if (self.count_end_heads.items[begin] == invalid_count_node) continue;
            self.count_tail = self.count_end_heads.items[begin];

            var emitted = false;
            if (self.dictionary.user_entries.len != 0) {
                try self.appendEntriesCount(input, begin, self.dictionary.user_entries, &emitted);
            }
            if (self.dictionary.trie_pair.len == 0) {
                try self.appendIndexedEntriesCount(input, begin, &emitted);
            } else {
                try self.appendTrieEntriesCount(input, begin, &emitted);
            }
            try self.appendUnknownCount(input, begin, emitted);
            self.releaseCountNodes(begin);
        }

        return self.bestCountEndNode(input.len);
    }

    fn appendEntries(self: *Worker, input: []const u8, begin: usize, entries: []const dict_mod.Entry, word_base: u32, emitted: *bool) !void {
        for (entries, 0..) |entry, word_id| {
            if (std.mem.startsWith(u8, input[begin..], entry.surface)) {
                const end = begin + entry.surface.len;
                try self.appendBestNode(begin, end, .{
                    .word_id = word_base + @as(u32, @intCast(word_id)),
                    .left_id = entry.left_id,
                    .right_id = entry.right_id,
                    .word_cost = entry.word_cost,
                });
                emitted.* = true;
            }
        }
    }

    fn appendTrieEntries(self: *Worker, input: []const u8, begin: usize, emitted: *bool) !void {
        const first_node = self.dictionary.trie_first[input[begin]];
        if (first_node == dict_mod.invalid_trie_node) return;
        var node_index: usize = @intCast(first_node);
        for (dict_mod.trieTerms(self.dictionary.trie_nodes, self.dictionary.trie_terms, node_index)) |term| {
            try self.appendBestNode(begin, begin + 1, .{
                .word_id = term.word_id,
                .left_id = term.left_id,
                .right_id = term.right_id,
                .word_cost = term.word_cost,
            });
            emitted.* = true;
        }
        var pos = begin + 1;
        if (rootBmpNode(self.dictionary, input, begin)) |root| {
            node_index = root.node_index;
            for (dict_mod.trieTerms(self.dictionary.trie_nodes, self.dictionary.trie_terms, node_index)) |term| {
                try self.appendBestNode(begin, root.end, .{
                    .word_id = term.word_id,
                    .left_id = term.left_id,
                    .right_id = term.right_id,
                    .word_cost = term.word_cost,
                });
                emitted.* = true;
            }
            pos = root.end;
        }
        if (pos == begin + 1 and pos < input.len) {
            const pair_index = (@as(usize, input[begin]) << 8) | @as(usize, input[begin + 1]);
            const pair_node = self.dictionary.trie_pair[pair_index];
            if (pair_node == dict_mod.invalid_trie_node) return;
            node_index = @intCast(pair_node);
            for (dict_mod.trieTerms(self.dictionary.trie_nodes, self.dictionary.trie_terms, node_index)) |term| {
                try self.appendBestNode(begin, begin + 2, .{
                    .word_id = term.word_id,
                    .left_id = term.left_id,
                    .right_id = term.right_id,
                    .word_cost = term.word_cost,
                });
                emitted.* = true;
            }
            pos = begin + 2;
        }
        if (self.dictionary.trie_triple.len != 0 and pos == begin + 2 and pos < input.len) {
            const triple_index = (@as(usize, input[begin]) << 16) | (@as(usize, input[begin + 1]) << 8) | @as(usize, input[begin + 2]);
            const triple_node = self.dictionary.trie_triple[triple_index];
            if (triple_node == dict_mod.invalid_trie_node) return;
            node_index = @intCast(triple_node);
            for (dict_mod.trieTerms(self.dictionary.trie_nodes, self.dictionary.trie_terms, node_index)) |term| {
                try self.appendBestNode(begin, begin + 3, .{
                    .word_id = term.word_id,
                    .left_id = term.left_id,
                    .right_id = term.right_id,
                    .word_cost = term.word_cost,
                });
                emitted.* = true;
            }
            pos = begin + 3;
        }
        while (pos < input.len) : (pos += 1) {
            node_index = self.findTrieEdge(node_index, input[pos]) orelse break;
            for (dict_mod.trieTerms(self.dictionary.trie_nodes, self.dictionary.trie_terms, node_index)) |term| {
                try self.appendBestNode(begin, pos + 1, .{
                    .word_id = term.word_id,
                    .left_id = term.left_id,
                    .right_id = term.right_id,
                    .word_cost = term.word_cost,
                });
                emitted.* = true;
            }
        }
    }

    inline fn findTrieEdge(self: *Worker, node_index: usize, byte: u8) ?usize {
        return dict_mod.findTrieChild(
            self.dictionary.trie_nodes,
            self.dictionary.trie_edges,
            self.dictionary.trie_check,
            self.dictionary.trie_child,
            node_index,
            byte,
        );
    }

    fn appendIndexedEntries(self: *Worker, input: []const u8, begin: usize, emitted: *bool) !void {
        for (self.dictionary.entry_index.buckets[input[begin]]) |word_id| {
            const entry = self.dictionary.entries[word_id];
            if (surfaceMatchesIndexed(input, begin, entry.surface)) {
                try self.appendBestNode(begin, begin + entry.surface.len, .{
                    .word_id = word_id,
                    .left_id = entry.left_id,
                    .right_id = entry.right_id,
                    .word_cost = entry.word_cost,
                });
                emitted.* = true;
            }
        }
    }

    inline fn appendEntriesCount(self: *Worker, input: []const u8, begin: usize, entries: []const dict_mod.Entry, emitted: *bool) !void {
        for (entries) |entry| {
            if (std.mem.startsWith(u8, input[begin..], entry.surface)) {
                self.appendBestCountNode(begin, begin + entry.surface.len, entry.left_id, entry.right_id, entry.word_cost);
                emitted.* = true;
            }
        }
    }

    inline fn appendTrieEntriesCount(self: *Worker, input: []const u8, begin: usize, emitted: *bool) !void {
        var node_index: usize = undefined;
        var pos: usize = begin + 1;
        if (rootBmpNodeAssumeValid(self.dictionary, input, begin)) |root| {
            // Valid UTF-8 dictionary surfaces cannot end after only the first
            // byte of a multibyte BMP scalar. Starting from the BMP root table
            // skips that empty first-byte term check on the common Japanese
            // count-only path.
            node_index = root.node_index;
            self.appendTrieCountTerms(begin, root.end, node_index, emitted);
            pos = root.end;
        } else {
            const first_node = self.dictionary.trie_first[input[begin]];
            if (first_node == dict_mod.invalid_trie_node) return;
            node_index = @intCast(first_node);
            self.appendTrieCountTerms(begin, begin + 1, node_index, emitted);
        }
        if (pos == begin + 1 and pos < input.len) {
            // The root pair table avoids the first trie edge lookup for the
            // common multibyte path. It is intentionally paired with the
            // compact count-term stream so count-only tokenization touches less
            // dictionary memory than full tokenization.
            const pair_index = (@as(usize, input[begin]) << 8) | @as(usize, input[begin + 1]);
            const pair_node = self.dictionary.trie_pair[pair_index];
            if (pair_node == dict_mod.invalid_trie_node) return;
            node_index = @intCast(pair_node);
            self.appendTrieCountTerms(begin, begin + 2, node_index, emitted);
            pos = begin + 2;
        }
        if (self.dictionary.trie_triple.len != 0 and pos == begin + 2 and pos < input.len) {
            // Kept as a conditional hook for dictionaries that may choose to
            // materialize it later. The default builder leaves it empty because
            // the dense 3-byte table costs too much memory for ipadic.
            const triple_index = (@as(usize, input[begin]) << 16) | (@as(usize, input[begin + 1]) << 8) | @as(usize, input[begin + 2]);
            const triple_node = self.dictionary.trie_triple[triple_index];
            if (triple_node == dict_mod.invalid_trie_node) return;
            node_index = @intCast(triple_node);
            self.appendTrieCountTerms(begin, begin + 3, node_index, emitted);
            pos = begin + 3;
        }
        while (pos < input.len) : (pos += 1) {
            node_index = self.findTrieEdge(node_index, input[pos]) orelse break;
            self.appendTrieCountTerms(begin, pos + 1, node_index, emitted);
        }
    }

    inline fn appendTrieCountTerms(self: *Worker, begin: usize, end: usize, node_index: usize, emitted: *bool) void {
        // Count-only trie nodes store a compact term stream. Iterating it here
        // avoids rebuilding slice values at every trie depth and keeps the
        // candidate append path shared across root, pair, triple, and edge hits.
        var index: usize = self.dictionary.trie_nodes[node_index].count_word_start;
        const stop: usize = self.dictionary.trie_nodes[node_index + 1].count_word_start;
        while (index < stop) : (index += 1) {
            const term = self.dictionary.trie_count_terms[index];
            self.appendBestCountNode(begin, end, term.left_id, term.right_id, term.word_cost);
            emitted.* = true;
        }
    }

    inline fn appendIndexedEntriesCount(self: *Worker, input: []const u8, begin: usize, emitted: *bool) !void {
        for (self.dictionary.entry_index.buckets[input[begin]]) |word_id| {
            const entry = self.dictionary.entries[word_id];
            if (surfaceMatchesIndexed(input, begin, entry.surface)) {
                self.appendBestCountNode(begin, begin + entry.surface.len, entry.left_id, entry.right_id, entry.word_cost);
                emitted.* = true;
            }
        }
    }

    fn appendUnknown(self: *Worker, input: []const u8, begin: usize, has_matched: bool) !void {
        if (has_matched and !self.dictionary.char_property.has_invoke) return;

        const first = nextCodepointWithEnd(input, begin) orelse return error.InvalidDictionary;
        if (has_matched and !self.dictionary.char_property.mayInvoke(first.ch)) return;
        const info = self.dictionary.char_property.info(first.ch);

        var emitted = false;
        const group_span = if (!info.category.group)
            if (info.category.length == 0)
                GroupSpan{ .end = first.end, .count = 0 }
            else
                groupSpanAfterFirstLimited(input, first.end, &self.dictionary.char_property, info, info.category.length)
        else if (self.max_grouping_len) |max|
            groupSpanAfterFirstLimited(input, first.end, &self.dictionary.char_property, info, @max(info.category.length, max +| 2))
        else
            self.groupSpanCached(input, begin, first.end, info);
        const end_group = group_span.end;
        const group_len = group_span.count;
        const max_len = @min(info.category.length, group_len);
        if (max_len <= max_cached_unknown_boundaries) {
            for (self.dictionary.unk_index.buckets[info.base_id]) |unk| {
                var grouped = false;
                if (info.category.group) {
                    const can_group = if (self.max_grouping_len) |max_grouping_len| blk: {
                        break :blk group_len -| 1 <= max_grouping_len;
                    } else true;
                    if (can_group) {
                        try self.appendBestNode(begin, end_group, .{
                            .word_id = unknown_word_base + unk.unk_id,
                            .left_id = unk.left_id,
                            .right_id = unk.right_id,
                            .word_cost = unk.word_cost,
                        });
                        emitted = true;
                        grouped = true;
                    }
                }
                var len: usize = 1;
                while (len <= max_len) : (len += 1) {
                    if (grouped and len == group_len) continue;
                    try self.appendBestNode(begin, try nthBoundary(input, begin, len), .{
                        .word_id = unknown_word_base + unk.unk_id,
                        .left_id = unk.left_id,
                        .right_id = unk.right_id,
                        .word_cost = unk.word_cost,
                    });
                    emitted = true;
                }
            }
        } else {
            emitted = try self.appendLongUnknown(input, begin, info, end_group, group_len, max_len);
        }

        if (!has_matched and !emitted) {
            const fallback = self.dictionary.unk_index.fallback_terms[info.base_id];
            try self.appendBestNode(begin, first.end, .{
                .word_id = unknown_word_base + fallback.unk_id,
                .left_id = fallback.left_id,
                .right_id = fallback.right_id,
                .word_cost = fallback.word_cost,
            });
        }
    }

    noinline fn appendLongUnknown(self: *Worker, input: []const u8, begin: usize, info: dict_mod.CharInfo, end_group: usize, group_len: usize, max_len: usize) !bool {
        var emitted = false;
        for (self.dictionary.unk_index.buckets[info.base_id]) |unk| {
            const grouped = if (info.category.group)
                if (self.max_grouping_len) |max_grouping_len| blk: {
                    break :blk group_len -| 1 <= max_grouping_len;
                } else true
            else
                false;
            const candidate = Candidate{
                .word_id = unknown_word_base + unk.unk_id,
                .left_id = unk.left_id,
                .right_id = unk.right_id,
                .word_cost = unk.word_cost,
            };
            const best = self.findBestPrev(candidate);
            if (grouped) {
                try self.appendBestNodeWithBest(begin, end_group, candidate, best);
                emitted = true;
            }
            var end = begin;
            var len: usize = 1;
            while (len <= max_len) : (len += 1) {
                end = nextBoundary(input, end) orelse return error.InvalidDictionary;
                if (grouped and len == group_len) continue;
                try self.appendBestNodeWithBest(begin, end, candidate, best);
                emitted = true;
            }
        }
        return emitted;
    }

    inline fn appendUnknownCount(self: *Worker, input: []const u8, begin: usize, has_matched: bool) !void {
        if (has_matched and !self.dictionary.char_property.has_invoke) return;

        const first = codepointWithEndAssumeValid(input, begin) orelse return error.InvalidDictionary;
        if (has_matched and !self.dictionary.char_property.mayInvoke(first.ch)) return;
        const info = self.dictionary.char_property.info(first.ch);

        var emitted = false;
        const group_span = if (!info.category.group)
            if (info.category.length == 0)
                GroupSpan{ .end = first.end, .count = 0 }
            else
                groupSpanAfterFirstLimitedAssumeValid(input, first.end, &self.dictionary.char_property, info, info.category.length)
        else if (self.max_grouping_len) |max|
            groupSpanAfterFirstLimitedAssumeValid(input, first.end, &self.dictionary.char_property, info, @max(info.category.length, max +| 2))
        else
            self.groupSpanCachedAssumeValid(input, begin, first.end, info);
        const end_group = group_span.end;
        const group_len = group_span.count;
        const max_len = @min(info.category.length, group_len);
        if (max_len <= max_cached_unknown_boundaries) {
            var len_ends_buf: [max_cached_unknown_boundaries]usize = undefined;
            var end = begin;
            var len: usize = 1;
            while (len <= max_len) : (len += 1) {
                end = nextBoundary(input, end) orelse return error.InvalidDictionary;
                len_ends_buf[len - 1] = end;
            }
            for (self.dictionary.unk_index.count_buckets[info.base_id]) |unk| {
                var grouped = false;
                if (info.category.group) {
                    const can_group = if (self.max_grouping_len) |max_grouping_len| blk: {
                        break :blk group_len -| 1 <= max_grouping_len;
                    } else true;
                    if (can_group) {
                        self.appendBestCountNode(begin, end_group, unk.left_id, unk.right_id, unk.word_cost);
                        emitted = true;
                        grouped = true;
                    }
                }
                len = 1;
                while (len <= max_len) : (len += 1) {
                    if (grouped and len == group_len) continue;
                    self.appendBestCountNode(begin, len_ends_buf[len - 1], unk.left_id, unk.right_id, unk.word_cost);
                    emitted = true;
                }
            }
        } else {
            emitted = try self.appendLongUnknownCount(input, begin, info, end_group, group_len, max_len);
        }

        if (!has_matched and !emitted) {
            const fallback = self.dictionary.unk_index.fallback_terms[info.base_id];
            self.appendBestCountNode(begin, first.end, fallback.left_id, fallback.right_id, fallback.word_cost);
        }
    }

    noinline fn appendLongUnknownCount(self: *Worker, input: []const u8, begin: usize, info: dict_mod.CharInfo, end_group: usize, group_len: usize, max_len: usize) !bool {
        var emitted = false;
        for (self.dictionary.unk_index.count_buckets[info.base_id]) |unk| {
            const grouped = if (info.category.group)
                if (self.max_grouping_len) |max_grouping_len| blk: {
                    break :blk group_len -| 1 <= max_grouping_len;
                } else true
            else
                false;
            const best = self.findBestCountPrev(begin, unk.left_id, unk.word_cost);
            if (grouped) {
                self.appendBestCountNodeWithBest(end_group, unk.right_id, best);
                emitted = true;
            }
            var end = begin;
            var len: usize = 1;
            while (len <= max_len) : (len += 1) {
                end = nextBoundary(input, end) orelse return error.InvalidDictionary;
                if (grouped and len == group_len) continue;
                self.appendBestCountNodeWithBest(end, unk.right_id, best);
                emitted = true;
            }
        }
        return emitted;
    }

    fn reset(self: *Worker, len: usize) !void {
        self.nodes.clearRetainingCapacity();
        self.young_nodes = 1;
        self.collect_at = if (self.collect_enabled) self.collect_interval else std.math.maxInt(usize);
        self.tokens.clearRetainingCapacity();
        self.group_cache = null;
        try self.end_heads.ensureTotalCapacity(self.allocator, len + 1);
        while (self.end_heads.items.len < len + 1) try self.end_heads.append(self.allocator, invalid_node);
        @memset(self.end_heads.items[0 .. len + 1], invalid_node);
    }

    fn resetCount(self: *Worker, len: usize) !void {
        self.count_nodes.clearRetainingCapacity();
        self.count_free = invalid_count_node;
        self.group_cache = null;
        try self.count_end_heads.ensureTotalCapacity(self.allocator, len + 1);
        while (self.count_end_heads.items.len < len + 1) try self.count_end_heads.append(self.allocator, invalid_count_node);
        @memset(self.count_end_heads.items[0 .. len + 1], invalid_count_node);
    }

    fn groupSpanCached(self: *Worker, input: []const u8, begin: usize, first_end: usize, info: dict_mod.CharInfo) GroupSpan {
        if (self.cachedGroupSpan(input, begin, info.category_ids)) |span| return span;
        const span = groupSpanAfterFirst(input, first_end, &self.dictionary.char_property, info);
        self.rememberGroupSpan(begin, span, info.category_ids);
        return span;
    }

    inline fn groupSpanCachedAssumeValid(self: *Worker, input: []const u8, begin: usize, first_end: usize, info: dict_mod.CharInfo) GroupSpan {
        if (self.cachedGroupSpan(input, begin, info.category_ids)) |span| return span;
        const span = groupSpanAfterFirstAssumeValid(input, first_end, &self.dictionary.char_property, info);
        self.rememberGroupSpan(begin, span, info.category_ids);
        return span;
    }

    inline fn cachedGroupSpan(self: *Worker, input: []const u8, begin: usize, category_ids: []const usize) ?GroupSpan {
        const cache = if (self.group_cache) |*value| value else return null;
        if (begin < cache.cursor or begin >= cache.end or !std.mem.eql(usize, cache.category_ids, category_ids)) return null;
        while (cache.cursor < begin) {
            cache.cursor = nextBoundary(input, cache.cursor) orelse return null;
            cache.remaining -= 1;
        }
        if (cache.cursor != begin) return null;
        return .{ .end = cache.end, .count = cache.remaining };
    }

    inline fn rememberGroupSpan(self: *Worker, begin: usize, span: GroupSpan, category_ids: []const usize) void {
        self.group_cache = .{
            .cursor = begin,
            .end = span.end,
            .remaining = span.count,
            .category_ids = category_ids,
        };
    }

    fn appendBestNode(self: *Worker, begin: usize, end: usize, candidate: Candidate) !void {
        const best = self.findBestPrev(candidate);
        try self.appendBestNodeWithBest(begin, end, candidate, best);
    }

    fn appendBestNodeWithBest(self: *Worker, begin: usize, end: usize, candidate: Candidate, best: BestPath) !void {
        _ = begin;
        const index = self.nodes.items.len;
        if (index >= invalid_node) return error.InputTooLarge;
        const node: Node = .{
            .word_id = candidate.word_id,
            .end = try narrowInputOffset(end),
            .right_id = candidate.right_id,
            .min_cost = best.cost,
            .prev_node = best.index,
            .next_end = self.end_heads.items[end],
        };
        // Reused workers have usually grown the lattice already; keep the
        // steady-state append inline and leave growth to the out-of-line path.
        if (index < self.nodes.capacity) {
            self.nodes.appendAssumeCapacity(node);
        } else {
            try self.nodes.append(self.allocator, node);
        }
        self.end_heads.items[end] = @intCast(index);
    }

    inline fn appendBestCountNode(self: *Worker, begin: usize, end: usize, left_id: u16, right_id: u16, word_cost: i32) void {
        // Keep the count-only candidate fields as scalar arguments. This
        // avoids materializing a short-lived candidate struct in the tight
        // dictionary and unknown-word loops.
        const best = self.findBestCountPrev(begin, left_id, word_cost);
        self.appendBestCountNodeWithBest(end, right_id, best);
    }

    inline fn appendBestCountNodeWithBest(self: *Worker, end: usize, right_id: u16, best: BestPath) void {
        const token_count = self.count_nodes.items[best.index].token_count + 1;
        var existing_index = self.count_end_heads.items[end];
        while (existing_index != invalid_count_node) : (existing_index = self.count_nodes.items[existing_index].next_end) {
            var existing = &self.count_nodes.items[existing_index];
            if (existing.right_id != right_id) continue;
            if (best.cost > existing.min_cost) return;
            existing.min_cost = best.cost;
            existing.token_count = token_count;
            return;
        }
        const free = self.count_free;
        if (free != invalid_count_node) {
            const node = &self.count_nodes.items[free];
            self.count_free = node.next_end;
            node.right_id = right_id;
            node.min_cost = best.cost;
            node.token_count = token_count;
            node.next_end = self.count_end_heads.items[end];
            self.count_end_heads.items[end] = free;
            return;
        }
        const index = self.count_nodes.items.len;
        if (index > std.math.maxInt(u32)) unreachable;
        // Grow out of line, then store the fields straight into the lattice
        // slot. Passing a node value to an append that may grow made the
        // compiler build it on the stack with narrow stores and copy it with
        // one 16-byte load, which cannot be store-forwarded and stalled every
        // count-lattice append.
        if (index >= self.count_nodes.capacity) self.count_nodes.ensureUnusedCapacity(self.allocator, 1) catch unreachable;
        const node = self.count_nodes.addOneAssumeCapacity();
        node.right_id = right_id;
        node.min_cost = best.cost;
        node.token_count = token_count;
        node.next_end = self.count_end_heads.items[end];
        self.count_end_heads.items[end] = @intCast(index);
    }

    inline fn appendCountNode(self: *Worker, node: CountNode) !void {
        // Criterion and production callers commonly reuse a worker after the
        // first tokenization has grown the lattice buffer. Use the unchecked
        // append on that steady-state path, while preserving the regular
        // growing append for larger inputs.
        if (self.count_nodes.items.len < self.count_nodes.capacity) {
            self.count_nodes.appendAssumeCapacity(node);
            return;
        }
        try self.count_nodes.append(self.allocator, node);
    }

    /// Drops the nodes added since the last collection that no best path can
    /// contain any more: those that end before `begin` and precede no node
    /// that ends later. Most candidates lose at once, so this keeps the
    /// lattice near the size of the paths instead of all words looked up.
    /// Node order, and with it the order of each position's list, is kept.
    noinline fn collectNodes(self: *Worker, begin: usize) !void {
        const young = self.young_nodes;
        const nodes = self.nodes.items;
        try self.kept_nodes.resize(self.allocator, (nodes.len - young + 63) / 64);
        const groups = self.kept_nodes.items;
        @memset(groups, .{ .bits = 0, .first = 0 });
        for (nodes[young..], young..) |*node, i| {
            if (node.end < begin) continue;
            // Mark it and its path, up to a part that is already marked.
            var index: u32 = @intCast(i);
            while (index >= young) {
                const group = &groups[(index - young) / 64];
                const bit = @as(u64, 1) << @truncate(index - young);
                if (group.bits & bit != 0) break;
                group.bits |= bit;
                index = nodes[index].prev_node;
            }
        }
        var kept = young;
        for (groups, 0..) |*group, group_index| {
            group.first = kept;
            var bits = group.bits;
            while (bits != 0) : (bits &= bits - 1) {
                // Both links point to older nodes, whose new index is known.
                // The list link of a node that ends before `begin` is dead.
                var node = nodes[young + group_index * 64 + @ctz(bits)];
                node.prev_node = keptIndex(groups, young, node.prev_node);
                if (node.end >= begin) {
                    if (node.next_end != invalid_node) node.next_end = keptIndex(groups, young, node.next_end);
                    // The newest node of a list comes last and stays its head.
                    self.end_heads.items[node.end] = kept;
                }
                nodes[kept] = node;
                kept += 1;
            }
        }
        self.nodes.shrinkRetainingCapacity(kept);
        self.young_nodes = kept;
        self.collect_at = @as(usize, kept) + self.collect_interval;
    }

    inline fn keptIndex(groups: []const KeptNodes, young: u32, index: u32) u32 {
        if (index < young) return index;
        const group = groups[(index - young) / 64];
        const bit = @as(u64, 1) << @truncate(index - young);
        return group.first + @popCount(group.bits & (bit - 1));
    }

    /// Copies the nodes ending at `begin` into `preds`. Every candidate word
    /// starting at `begin` searches the same predecessors, so walking their
    /// linked list once and scanning an array afterwards avoids a dependent
    /// load per node and candidate. No node ending at `begin` is added while
    /// `begin` is being extended, since words are never empty.
    inline fn gatherPreds(self: *Worker, begin: usize) !void {
        self.pred_left_id = no_left_id;
        self.preds.clearRetainingCapacity();
        const nodes = self.nodes.items;
        var index = self.end_heads.items[begin];
        while (index != invalid_node) {
            const node = &nodes[index];
            try self.preds.append(self.allocator, .{ .min_cost = node.min_cost, .right_id = node.right_id, .index = index });
            index = node.next_end;
        }
    }

    /// Best predecessor of `candidate` among `preds`; ties keep the first in
    /// list order. Homographs are often adjacent and share a left id, so the
    /// result for the last left id is reused.
    inline fn findBestPrev(self: *Worker, candidate: Candidate) BestPath {
        if (self.pred_left_id != candidate.left_id) {
            const row_start = @as(usize, candidate.left_id) * self.dictionary.matrix.right_size;
            const matrix_row = self.dictionary.matrix.costs[row_start .. row_start + self.dictionary.matrix.right_size];
            const preds = self.preds.items;
            var best: BestPath = .{
                .index = preds[0].index,
                .cost = preds[0].min_cost + @as(i32, matrix_row[preds[0].right_id]),
            };
            for (preds[1..]) |pred| {
                const cost = pred.min_cost + @as(i32, matrix_row[pred.right_id]);
                // Selects rather than a branch: which predecessor wins is
                // hard to predict.
                const better = cost < best.cost;
                best.cost = if (better) cost else best.cost;
                best.index = if (better) pred.index else best.index;
            }
            self.pred_left_id = candidate.left_id;
            self.pred_best = best;
        }
        return .{ .index = self.pred_best.index, .cost = self.pred_best.cost + candidate.word_cost };
    }

    inline fn findBestCountPrev(self: *Worker, begin: usize, left_id: u16, word_cost: i32) BestPath {
        const first_index = self.count_end_heads.items[begin];
        if (first_index == invalid_count_node) unreachable;
        const row_start = @as(usize, left_id) * self.dictionary.matrix.right_size;
        const matrix_row = self.dictionary.matrix.costs[row_start .. row_start + self.dictionary.matrix.right_size];
        const nodes = self.count_nodes.items;
        // The first predecessor seeds the scan; for the common single-
        // predecessor position the loop below does not run at all.
        var best_index = first_index;
        var best_cost: i32 = nodes[first_index].min_cost + @as(i32, matrix_row[nodes[first_index].right_id]);
        var tail = first_index;
        var prev_index = nodes[first_index].next_end;
        while (prev_index != invalid_count_node) : (prev_index = nodes[prev_index].next_end) {
            tail = prev_index;
            const prev = nodes[prev_index];
            const cost = prev.min_cost + @as(i32, matrix_row[prev.right_id]);
            // Ties keep the later list entry.
            if (cost <= best_cost) {
                best_index = prev_index;
                best_cost = cost;
            }
        }
        self.count_tail = tail;
        return .{ .index = best_index, .cost = best_cost + word_cost };
    }

    /// Returns the nodes ending at `begin` to the free list. Any predecessor
    /// search at `begin` left the list's tail in `count_tail`; without one it
    /// is the head, and only that node is reused.
    inline fn releaseCountNodes(self: *Worker, begin: usize) void {
        self.count_nodes.items[self.count_tail].next_end = self.count_free;
        self.count_free = self.count_end_heads.items[begin];
    }

    fn bestEndNode(self: *Worker, end: usize) !u32 {
        var best_index: u32 = invalid_node;
        var best_cost: i32 = std.math.maxInt(i32);
        var index = self.end_heads.items[end];
        // The path ends at EOS (left id 0): include its connection cost, as MeCab does, so the
        // last word is chosen like any other (row 0 of the matrix).
        const eos_row = self.dictionary.matrix.costs[0..self.dictionary.matrix.right_size];
        while (index != invalid_node) : (index = self.nodes.items[index].next_end) {
            const cost = self.nodes.items[index].min_cost + @as(i32, eos_row[self.nodes.items[index].right_id]);
            if (best_index == invalid_node or cost < best_cost) {
                best_index = index;
                best_cost = cost;
            }
        }
        if (best_index == invalid_node) return error.NoPath;
        return best_index;
    }

    fn bestCountEndNode(self: *Worker, end: usize) !u32 {
        const first_index = self.count_end_heads.items[end];
        if (first_index == invalid_count_node) return error.NoPath;
        if (self.count_nodes.items[first_index].next_end == invalid_count_node) {
            // The final byte offset commonly has a single surviving right-id
            // state after count-only deduplication. Return it directly instead
            // of entering the generic best-node scan.
            return first_index;
        }
        var best_index: u32 = invalid_count_node;
        var best_cost: i32 = std.math.maxInt(i32);
        var index = first_index;
        const eos_row = self.dictionary.matrix.costs[0..self.dictionary.matrix.right_size];
        while (index != invalid_count_node) : (index = self.count_nodes.items[index].next_end) {
            const cost = self.count_nodes.items[index].min_cost + @as(i32, eos_row[self.count_nodes.items[index].right_id]);
            if (best_index == invalid_count_node or cost < best_cost) {
                best_index = index;
                best_cost = cost;
            }
        }
        return best_index;
    }

    fn backtrace(self: *Worker, input: []const u8, start_index: u32, comptime with_features: bool) !void {
        // The per-position list heads are dead once the best end node is
        // known, and a path has at most one node per input byte, so the heads
        // buffer doubles as scratch for the path's node indexes. Collecting
        // them in one (serially dependent) walk lets the fill loop below read
        // the nodes in ascending order with independent loads instead of
        // walking the `prev_node` chain a second time.
        const path = self.end_heads.items;
        var count: usize = 0;
        var index = start_index;
        while (self.nodes.items[index].prev_node != invalid_node) {
            path[count] = index;
            count += 1;
            index = self.nodes.items[index].prev_node;
        }

        try self.tokens.resize(self.allocator, count);
        // Features are filled in the same pass when requested, so the token
        // array is written once.
        const compact = with_features and self.dictionary.features_compact;
        if (compact) try self.beginCompactFeatures(count);
        var start: usize = 0;
        for (self.tokens.items, 0..) |*token, i| {
            const node = self.nodes.items[path[count - 1 - i]];
            const end: usize = @intCast(node.end);
            token.* = .{
                .start = start,
                .end = end,
                .feature_ptr = "".ptr,
                .feature_len = 0,
                .word_id = node.word_id,
                .total_cost = node.min_cost,
            };
            if (compact) {
                try self.fillCompactFeature(input, token, &self.feature_spans.items[i]);
            } else if (with_features) {
                token.setFeature(self.featureFor(node.word_id));
            }
            start = end;
        }
        if (compact) self.endCompactFeatures();
    }

    fn featureFor(self: *const Worker, word_id: u32) []const u8 {
        if (word_id >= unknown_word_base) return self.dictionary.unk_entries[word_id - unknown_word_base].feature;
        if (word_id >= (1 << 30)) return self.dictionary.user_entries[word_id - (1 << 30)].feature;
        if (self.dictionary.entry_feature_offsets.len != 0) return self.dictionary.entryFeature(word_id);
        return self.dictionary.entries[word_id].feature;
    }
};

/// Connection-id weights measured on sample text, for
/// `Dictionary.renumberConnectionIds`: every line of `sample` is tokenized
/// and each connection-matrix lookup of the Viterbi search is counted
/// (candidate left id = row, predecessor right id = column). The dictionary
/// must keep its entries (e.g. one built from raw files).
pub fn sampleConnectionIdWeights(allocator: Allocator, dictionary: *const dict_mod.Dictionary, sample: []const u8) !dict_mod.ConnectionIdWeights {
    const weights = try dict_mod.ConnectionIdWeights.init(allocator, dictionary.matrix.left_size, dictionary.matrix.right_size);
    errdefer weights.deinit(allocator);
    var worker = Worker.init(allocator, dictionary, null);
    defer worker.deinit();
    worker.collect_enabled = false;
    var heads: std.ArrayList(u32) = .empty;
    defer heads.deinit(allocator);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(allocator);
    var lines = std.mem.splitScalar(u8, sample, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        _ = worker.tokenize(line) catch |err| switch (err) {
            error.NoPath => continue,
            else => return err,
        };
        // `backtrace` reuses the end-position heads, so rebuild the lists.
        const nodes = worker.nodes.items;
        try heads.resize(allocator, line.len + 1);
        @memset(heads.items, invalid_node);
        try next.resize(allocator, nodes.len);
        for (nodes, 0..) |node, i| {
            next.items[i] = heads.items[node.end];
            heads.items[node.end] = @intCast(i);
        }
        for (nodes[1..]) |node| {
            const left_id = if (node.word_id >= unknown_word_base)
                dictionary.unk_entries[node.word_id - unknown_word_base].left_id
            else if (node.word_id >= (1 << 30))
                dictionary.user_entries[node.word_id - (1 << 30)].left_id
            else if (node.word_id < dictionary.entries.len)
                dictionary.entries[node.word_id].left_id
            else
                return error.InvalidDictionary;
            var prev = heads.items[nodes[node.prev_node].end];
            while (prev != invalid_node) : (prev = next.items[prev]) {
                if (left_id < weights.left.len) weights.left[left_id] += 1;
                const right_id = nodes[prev].right_id;
                if (right_id < weights.right.len) weights.right[right_id] += 1;
            }
        }
    }
    return weights;
}

fn narrowInputOffset(offset: usize) !u32 {
    if (offset > std.math.maxInt(u32)) return error.InputTooLarge;
    return @intCast(offset);
}

inline fn nextBoundary(input: []const u8, start: usize) ?usize {
    if (start >= input.len) return null;
    const byte = input[start];
    const len: usize = if (byte < 0x80)
        1
    else if ((byte & 0xe0) == 0xc0)
        2
    else if ((byte & 0xf0) == 0xe0)
        3
    else
        4;
    return start + len;
}

const RootBmpNode = struct {
    node_index: usize,
    end: usize,
};

inline fn rootBmpNode(dictionary: *const dict_mod.Dictionary, input: []const u8, begin: usize) ?RootBmpNode {
    if (dictionary.trie_bmp.len == 0) return null;
    const b0 = input[begin];
    if (b0 < 0xc2 or b0 >= 0xf0) return null;

    // The table is keyed by the first complete BMP codepoint, not by raw UTF-8
    // bytes. That keeps the memory cost at 256 KiB while skipping the pair
    // table plus one edge lookup for common three-byte Japanese starters.
    if (b0 < 0xe0) {
        if (begin + 2 > input.len) return null;
        const b1 = input[begin + 1];
        if (!isUtf8Continuation(b1)) return null;
        const cp = (@as(usize, b0 & 0x1f) << 6) | @as(usize, b1 & 0x3f);
        const node = dictionary.trie_bmp[cp];
        if (node == dict_mod.invalid_trie_node) return null;
        return .{ .node_index = @intCast(node), .end = begin + 2 };
    }

    if (begin + 3 > input.len) return null;
    const b1 = input[begin + 1];
    const b2 = input[begin + 2];
    if (!isUtf8Continuation(b1) or !isUtf8Continuation(b2)) return null;
    const cp = (@as(usize, b0 & 0x0f) << 12) | (@as(usize, b1 & 0x3f) << 6) | @as(usize, b2 & 0x3f);
    if (cp >= 0xd800 and cp <= 0xdfff) return null;
    const node = dictionary.trie_bmp[cp];
    if (node == dict_mod.invalid_trie_node) return null;
    return .{ .node_index = @intCast(node), .end = begin + 3 };
}

inline fn rootBmpNodeAssumeValid(dictionary: *const dict_mod.Dictionary, input: []const u8, begin: usize) ?RootBmpNode {
    if (dictionary.trie_bmp.len == 0) return null;
    const b0 = input[begin];
    if (b0 < 0xc2 or b0 >= 0xf0) return null;

    // Count-only FFI callers pass Rust `&str`, so this path can trust UTF-8
    // continuation bytes and avoid repeating validation before the hot BMP
    // trie lookup. The checked helper remains available for full tokenization.
    if (b0 < 0xe0) {
        if (begin + 2 > input.len) return null;
        const cp = (@as(usize, b0 & 0x1f) << 6) | @as(usize, input[begin + 1] & 0x3f);
        const node = dictionary.trie_bmp[cp];
        if (node == dict_mod.invalid_trie_node) return null;
        return .{ .node_index = @intCast(node), .end = begin + 2 };
    }

    if (begin + 3 > input.len) return null;
    const cp = (@as(usize, b0 & 0x0f) << 12) | (@as(usize, input[begin + 1] & 0x3f) << 6) | @as(usize, input[begin + 2] & 0x3f);
    const node = dictionary.trie_bmp[cp];
    if (node == dict_mod.invalid_trie_node) return null;
    return .{ .node_index = @intCast(node), .end = begin + 3 };
}

inline fn isUtf8Continuation(byte: u8) bool {
    return (byte & 0xc0) == 0x80;
}

fn nthBoundary(input: []const u8, start: usize, n: usize) !usize {
    var end = start;
    var i: usize = 0;
    while (i < n) : (i += 1) end = nextBoundary(input, end) orelse return error.InvalidDictionary;
    return end;
}

inline fn nextCodepoint(input: []const u8, start: usize) ?u21 {
    return (nextCodepointWithEnd(input, start) orelse return null).ch;
}

const CodepointWithEnd = struct {
    ch: u21,
    end: usize,
};

inline fn nextCodepointWithEnd(input: []const u8, start: usize) ?CodepointWithEnd {
    if (start >= input.len) return null;
    const b0 = input[start];
    if (b0 < 0x80) return .{ .ch = b0, .end = start + 1 };

    const end = nextBoundary(input, start) orelse return null;
    if (end > input.len) return null;
    const bytes = input[start..end];
    const ch: u21 = switch (bytes.len) {
        2 => (@as(u21, b0 & 0x1f) << 6) | @as(u21, bytes[1] & 0x3f),
        3 => (@as(u21, b0 & 0x0f) << 12) | (@as(u21, bytes[1] & 0x3f) << 6) | @as(u21, bytes[2] & 0x3f),
        4 => (@as(u21, b0 & 0x07) << 18) | (@as(u21, bytes[1] & 0x3f) << 12) | (@as(u21, bytes[2] & 0x3f) << 6) | @as(u21, bytes[3] & 0x3f),
        else => return null,
    };
    return .{ .ch = ch, .end = end };
}

inline fn codepointAtAssumeValid(input: []const u8, start: usize) ?u21 {
    return (codepointWithEndAssumeValid(input, start) orelse return null).ch;
}

inline fn codepointWithEndAssumeValid(input: []const u8, start: usize) ?CodepointWithEnd {
    if (start >= input.len) return null;
    const b0 = input[start];
    if (b0 < 0x80) return .{ .ch = b0, .end = start + 1 };
    if (b0 < 0xe0) {
        if (start + 2 > input.len) return null;
        return .{
            .ch = (@as(u21, b0 & 0x1f) << 6) | @as(u21, input[start + 1] & 0x3f),
            .end = start + 2,
        };
    }
    if (b0 < 0xf0) {
        if (start + 3 > input.len) return null;
        return .{
            .ch = (@as(u21, b0 & 0x0f) << 12) | (@as(u21, input[start + 1] & 0x3f) << 6) | @as(u21, input[start + 2] & 0x3f),
            .end = start + 3,
        };
    }
    if (start + 4 > input.len) return null;
    return .{
        .ch = (@as(u21, b0 & 0x07) << 18) | (@as(u21, input[start + 1] & 0x3f) << 12) | (@as(u21, input[start + 2] & 0x3f) << 6) | @as(u21, input[start + 3] & 0x3f),
        .end = start + 4,
    };
}

const GroupSpan = struct {
    end: usize,
    count: usize,
};

inline fn groupSpanAfterFirstLimited(
    input: []const u8,
    first_end: usize,
    char_property: *const dict_mod.CharProperty,
    start_info: dict_mod.CharInfo,
    max_count: usize,
) GroupSpan {
    var end = first_end;
    var count: usize = 1;
    while (end < input.len and count < max_count) {
        const next = nextCodepointWithEnd(input, end) orelse break;
        const info = char_property.info(next.ch);
        if (!intersects(start_info.category_ids, info.category_ids)) break;
        end = next.end;
        count += 1;
    }
    return .{ .end = end, .count = count };
}

inline fn groupSpanAfterFirstLimitedAssumeValid(
    input: []const u8,
    first_end: usize,
    char_property: *const dict_mod.CharProperty,
    start_info: dict_mod.CharInfo,
    max_count: usize,
) GroupSpan {
    var end = first_end;
    var count: usize = 1;
    while (end < input.len and count < max_count) {
        const next = codepointWithEndAssumeValid(input, end) orelse break;
        const info = char_property.info(next.ch);
        if (!intersects(start_info.category_ids, info.category_ids)) break;
        end = next.end;
        count += 1;
    }
    return .{ .end = end, .count = count };
}

fn groupSpanAfterFirst(input: []const u8, first_end: usize, char_property: *const dict_mod.CharProperty, start_info: dict_mod.CharInfo) GroupSpan {
    // The caller has already decoded and classified the first character.
    // Start from the next UTF-8 boundary to avoid repeating that work while
    // preserving MeCab-style grouping semantics.
    var end = first_end;
    var count: usize = 1;
    while (end < input.len) {
        const ch = nextCodepoint(input, end) orelse break;
        const info = char_property.info(ch);
        if (!intersects(start_info.category_ids, info.category_ids)) break;
        end = nextBoundary(input, end) orelse break;
        count += 1;
    }
    return .{ .end = end, .count = count };
}

fn groupSpanAfterFirstAssumeValid(input: []const u8, first_end: usize, char_property: *const dict_mod.CharProperty, start_info: dict_mod.CharInfo) GroupSpan {
    // Count-only FFI callers pass Rust `&str`, so grouping can use the same
    // unchecked UTF-8 decoder as the surrounding count hot path.
    var end = first_end;
    var count: usize = 1;
    while (end < input.len) {
        const next = codepointWithEndAssumeValid(input, end) orelse break;
        const info = char_property.info(next.ch);
        if (!intersects(start_info.category_ids, info.category_ids)) break;
        end = next.end;
        count += 1;
    }
    return .{ .end = end, .count = count };
}

fn intersects(a: []const usize, b: []const usize) bool {
    for (a) |ai| for (b) |bi| if (ai == bi) return true;
    return false;
}

inline fn surfaceMatchesIndexed(input: []const u8, begin: usize, surface: []const u8) bool {
    if (surface.len > input.len - begin) return false;
    if (surface.len <= 1) return true;
    // Indexed buckets are keyed by the first byte, so compare only the suffix
    // here and avoid re-reading the byte that selected the bucket.
    return std.mem.eql(u8, input[begin + 1 .. begin + surface.len], surface[1..]);
}
