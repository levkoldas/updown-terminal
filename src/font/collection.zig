//! Fontconfig patterns are immutable and live longer than every FT_Face,
//! including those opened by the raster thread. Indices never refer to a
//! recyclable cache slot.
const std = @import("std");
const c = @import("c");
const vt = @import("vt");
const alloc = std.heap.c_allocator;

pub const Source = struct {
    file: [*:0]const u8,
    index: c_int,
    charset: *c.FcCharSet,
    color: bool,

    // Fontconfig patterns need not intern equivalent filenames. The
    // index includes the named instance as well as the collection face.
    pub fn sameFace(self: *const Source, other: *const Source) bool {
        return self == other or (self.index == other.index and
            (self.file == other.file or c.strcmp(self.file, other.file) == 0));
    }

    fn covers(self: Source, points: []const u32, comptime canonical: bool) bool {
        var run: MarkRun = .{};
        for (points, 0..) |cp, i| {
            if (i > 0 and cp == points[i - 1]) {
                // Literal coverage is identical for both. A decomposition
                // is reusable only within its mark run: the second base
                // may have a selector that the first one didn't.
                if (!canonical or i != run.end) continue;
            }
            if (ignorable(cp)) continue;
            var base = cp;
            // The Hangul shaper expands a missing LVT syllable all the
            // way to L,V,T. It cannot stop at the Unicode LV,T midpoint.
            while ((base != cp and hangulSyllable(base)) or c.FcCharSetHasChar(self.charset, base) == 0) {
                if (!canonical) return false;
                var mark: u32 = undefined;
                if (!decomposeForCoverage(c.hb_unicode_funcs_get_default(), base, &base, &mark) or
                    (mark != 0 and c.FcCharSetHasChar(self.charset, mark) == 0) or run.selected(points, i)) return false;
            }
        }
        return true;
    }

    // For a marked cell HB tries the full decomposition even when the
    // starter itself is mapped. If it can expand past a missing intermediate
    // glyph it can't compose back through that gap to join the next mark.
    // Hangul combines syllables before the OT normalizer, not after it.
    fn keepsStarter(self: Source, points: []const u32) bool {
        var base = points[0];
        if (base < 128 or hangulSyllable(base)) return true;
        const unicode = c.hb_unicode_funcs_get_default();
        var missing = c.FcCharSetHasChar(self.charset, base) == 0;
        var mark: u32 = undefined;
        while (decomposeForCoverage(unicode, base, &base, &mark)) {
            if (mark != 0 and c.FcCharSetHasChar(self.charset, mark) == 0) break;
            if (c.FcCharSetHasChar(self.charset, base) == 0) {
                missing = true;
            } else if (missing) {
                var run: MarkRun = .{};
                return run.selected(points, 0);
            }
        }
        return true;
    }
};

// HarfBuzz's normalizer tries U+2010 when the non-breaking hyphen is
// absent. Neither hyphen composes with marks, so the replacement is a
// singleton alternative for coverage. Leave the input spelling to HB.
fn decomposeForCoverage(unicode: ?*c.hb_unicode_funcs_t, cp: u32, base: *u32, mark: *u32) bool {
    switch (cp) {
        // HarfBuzz's decompose_indic keeps these letters intact. A face
        // with only their Unicode components would leave a missing base.
        0x0931, 0x09dc, 0x09dd, 0x0b94 => return false,
        0x2011 => {
            base.* = 0x2010;
            mark.* = 0;
            return true;
        },
        else => return c.hb_unicode_decompose(unicode, cp, base, mark) != 0,
    }
}

// HarfBuzz can substitute SPACE or our invisible glyph for these Zs
// characters. OGHAM SPACE MARK is visible and needs a real cmap entry.
fn fallbackSpace(cp: u32) bool {
    return switch (cp) {
        0x0020, 0x00a0, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn hangulSyllable(cp: u32) bool {
    return cp >= 0xac00 and cp <= 0xd7a3;
}

fn variationSelector(cp: u32) bool {
    return (cp >= 0xfe00 and cp <= 0xfe0f) or (cp >= 0xe0100 and cp <= 0xe01ef);
}

// HarfBuzz skips decomposition for a base and its following marks if
// any of those marks is a variation selector. This is a category boundary,
// not a combining-class boundary (selectors themselves have class zero).
// Inspect only runs that actually need a decomposition, at most once each.
const MarkRun = struct {
    end: usize = 0,
    has_selector: bool = undefined,

    fn mark(cp: u32) bool {
        return switch (c.hb_unicode_general_category(c.hb_unicode_funcs_get_default(), cp)) {
            c.HB_UNICODE_GENERAL_CATEGORY_SPACING_MARK, c.HB_UNICODE_GENERAL_CATEGORY_ENCLOSING_MARK, c.HB_UNICODE_GENERAL_CATEGORY_NON_SPACING_MARK => true,
            else => false,
        };
    }

    fn selected(self: *MarkRun, points: []const u32, i: usize) bool {
        // Hangul expands missing syllables in its script preprocessor,
        // before the OT normalizer sees the selector on the last Jamo.
        if (hangulSyllable(points[i])) return false;
        if (i < self.end) return self.has_selector;
        var start = i;
        while (start > self.end and mark(points[start])) start -= 1;
        self.end = i + 1;
        while (self.end < points.len and mark(points[self.end])) self.end += 1;
        self.has_selector = for (points[start..self.end]) |cp| {
            if (variationSelector(cp)) break true;
        } else false;
        return self.has_selector;
    }
};

// HarfBuzz's compose_indic deliberately recomposes Bengali YYA despite
// its Unicode composition exclusion. Use that rule for every join,
// including a nukta reached across an unconsumed lower-class mark.
fn composeForCoverage(unicode: ?*c.hb_unicode_funcs_t, starter: u32, mark: u32, out: *u32) bool {
    if (starter == 0x09af and mark == 0x09bc) {
        out.* = 0x09df;
        return true;
    }
    return c.hb_unicode_compose(unicode, starter, mark, out) != 0;
}

// Count the following scalars consumed by one HarfBuzz composition.
// Unicode NFC alone also combines pairs of letters (Kirat Rai) and
// pairs of split vowel signs. The OT normalizer only recomposes marks,
// and the Indic and USE shapers never use a mark as their starter.
fn composePrefix(unicode: ?*c.hb_unicode_funcs_t, starter: u32, suffix: []const u32, out: *u32) usize {
    if (!composeForCoverage(unicode, starter, suffix[0], out)) return 0;
    if (!hangulSyllable(out.*)) {
        if (starter >= 0x300 and (MarkRun.mark(starter) or !MarkRun.mark(suffix[0]))) return 0;
        return 1;
    }
    // Hangul composes before normalization. L,V,T must form a full
    // syllable or keep all three letters, never an LV and detached T.
    if (suffix[0] >= 0x1161 and suffix[0] <= 0x1175 and suffix.len > 1) {
        const t = suffix[1];
        if ((t >= 0x11a8 and t <= 0x11ff) or (t >= 0xd7cb and t <= 0xd7fb)) {
            if (c.hb_unicode_compose(unicode, out.*, t, out) == 0) return 0;
            return 2;
        }
    }
    return 1;
}

// Match HarfBuzz's default ignorables. They affect shaping, but requiring
// a cmap entry for e.g. a bidi control can displace the entire base cluster.
fn ignorable(cp: u32) bool {
    return switch (cp) {
        0x00ad, 0x034f, 0x061c, 0x17b4...0x17b5, 0x180b...0x180f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0xfe00...0xfe0f, 0xfeff, 0xfff0...0xfff8, 0x1d173...0x1d17a, 0xe0000...0xe0fff => true,
        else => false,
    };
}

// Fontconfig returns a whole 256-codepoint coverage page at a time. Scan
// only as far as the first text face for this codepoint, and retain every
// earlier match on the same page. Even a page of missing characters costs
// one scan of the untrimmed catalog, not one scan per unique character.
const Page = struct {
    base: u32,
    next: usize,
    seen: [c.FC_CHARSET_MAP_SIZE]u32,
    faces: [256]u16,

    fn lookup(self: *Page, catalog: *Catalog, cp: u32, limit: usize) !?u16 {
        const offset: u8 = @truncate(cp);
        const base = cp - offset;
        if (self.base != base) {
            self.base = base;
            self.next = 0;
            self.seen = @splat(0);
        }
        const bit = @as(u32, 1) << @as(u5, @truncate(offset));
        while (self.seen[offset / 32] & bit == 0) {
            if (self.next >= limit or (self.next == catalog.sources.len and !try catalog.loadNext())) return null;
            const i = self.next;
            self.next += 1;
            const source = &catalog.sources[i];
            if (source.color) continue;
            var cursor = base;
            var map: [c.FC_CHARSET_MAP_SIZE]u32 = undefined;
            if (c.FcCharSetNextPage(source.charset, &map, &cursor) != base) continue;
            for (map, &self.seen, 0..) |word, *seen, block| {
                var added = word & ~seen.*;
                seen.* |= word;
                if (added == std.math.maxInt(u32)) {
                    // A CJK face often supplies an entire block at once.
                    @memset(self.faces[block * 32 ..][0..32], @intCast(i));
                    continue;
                }
                while (added != 0) : (added &= added - 1) {
                    self.faces[block * 32 + @ctz(added)] = @intCast(i);
                }
            }
        }
        return if (self.faces[offset] < limit) self.faces[offset] else null;
    }
};

pub const default_family = "monospace";

pub const Catalog = struct {
    set: *c.FcFontSet,
    // Reserve stable addresses once; a worker or an open FT face can
    // still be using an earlier source as we decode the next pattern.
    sources: []Source,
    next_pattern: usize = 0,
    colors: std.ArrayList(u16) = .empty,
    primary_ascii: bool = false,
    // Two lazily allocated ways keep colliding Unicode blocks resident
    // when a row alternates between them. The first way is most recent.
    pages: [page_count / 2][2]?*Page = @splat(@splat(null)),
    clusters: ?*[cache_size]Cluster = null,
    alternatives: ?*[cache_size]Alternatives = null,

    const page_count = 128;
    const cache_size = 64;
    // Unicode 17 RGI ZWJ sequences span up to ten codepoints.
    const cluster_limit = 10;

    // Direct text hits need neither table. Even a style that renders
    // emoji needn't allocate lists for multi-face accent searches.
    fn cacheSlot(comptime T: type, table: *?*[cache_size]T, hash: u64) !*T {
        const slots = table.* orelse blk: {
            const fresh = try alloc.create([cache_size]T);
            fresh.* = @splat(.{});
            table.* = fresh;
            break :blk fresh;
        };
        return &slots[hash % slots.len];
    }

    const Cluster = struct {
        points: [cluster_limit]u32 = undefined,
        len: u8 = 0,
        face: u16 = undefined,
        color: bool = undefined,
    };

    // After the first face supporting a required character fails, only
    // consider later faces supporting that same character. A changing base
    // with a rare accent otherwise scans hundreds of unrelated fonts per
    // cell. Extend lazily: a bounded composition probe must not exhaust or
    // skip the remainder of the ordered catalog.
    const Alternatives = struct {
        point: u32 = undefined,
        scanned: usize = 0,
        matches: std.ArrayList(u16) = .empty,

        fn next(self: *Alternatives, catalog: *Catalog, cursor: *usize, limit: usize) !?usize {
            if (cursor.* < self.matches.items.len) {
                const index = self.matches.items[cursor.*];
                if (index >= limit) return null;
                cursor.* += 1;
                return index;
            }
            while (self.scanned < limit) : (self.scanned += 1) {
                const i = self.scanned;
                if (i == catalog.sources.len and !try catalog.loadNext()) return null;
                const source = &catalog.sources[i];
                if (source.color or c.FcCharSetHasChar(source.charset, self.point) == 0) continue;
                try self.matches.append(alloc, @intCast(i));
                self.scanned += 1;
                cursor.* += 1;
                return i;
            }
            return null;
        }
    };

    pub fn init(style: u2) !Catalog {
        return initConfigured(style, default_family);
    }

    pub fn initConfigured(style: u2, family: [:0]const u8) !Catalog {
        const pat = c.FcPatternCreate() orelse return error.OutOfMemory;
        defer c.FcPatternDestroy(pat);
        if (c.FcPatternAddString(pat, c.FC_FAMILY, family.ptr) == 0 or
            c.FcPatternAddInteger(pat, c.FC_SPACING, c.FC_MONO) == 0 or
            (style & 1 != 0 and c.FcPatternAddInteger(pat, c.FC_WEIGHT, c.FC_WEIGHT_BOLD) == 0) or
            (style & 2 != 0 and c.FcPatternAddInteger(pat, c.FC_SLANT, c.FC_SLANT_ITALIC) == 0) or
            c.FcConfigSubstitute(null, pat, c.FcMatchPattern) == 0) return error.FontConfig;
        c.FcDefaultSubstitute(pat);
        var result: c.FcResult = undefined;
        // Don't trim by the union of preceding charsets. A font that adds
        // no individual codepoints may be the only one covering a cluster.
        const set = c.FcFontSort(null, pat, 0, null, &result) orelse return error.FontConfig;
        errdefer c.FcFontSetDestroy(set);
        if (result != c.FcResultMatch or set.*.nfont <= 0) return error.NoFonts;
        return fromSet(set);
    }

    fn fromSet(set: *c.FcFontSet) !Catalog {
        const sources = try alloc.alloc(Source, @intCast(set.*.nfont));
        errdefer alloc.free(sources);
        var catalog: Catalog = .{ .set = set, .sources = sources[0..0] };
        errdefer catalog.colors.deinit(alloc);
        if (!try catalog.loadNext()) return error.NoFonts;
        // Printable ASCII occupies three words in the first coverage page.
        var page: [c.FC_CHARSET_MAP_SIZE]u32 = undefined;
        var cursor: u32 = 0;
        catalog.primary_ascii = !sources[0].color and c.FcCharSetFirstPage(sources[0].charset, &page, &cursor) == 0 and
            page[1] == 0xffffffff and page[2] == 0xffffffff and page[3] & 0x7fffffff == 0x7fffffff;
        return catalog;
    }

    fn loadNext(self: *Catalog) !bool {
        while (self.next_pattern < self.set.nfont) : (self.next_pattern += 1) {
            const font = self.set.fonts[self.next_pattern];
            var file: [*c]u8 = null;
            var index: c_int = 0;
            var charset: ?*c.FcCharSet = null;
            var color: c.FcBool = 0;
            if (c.FcPatternGetString(font, c.FC_FILE, 0, &file) != c.FcResultMatch or
                c.FcPatternGetCharSet(font, c.FC_CHARSET, 0, &charset) != c.FcResultMatch) continue;
            _ = c.FcPatternGetInteger(font, c.FC_INDEX, 0, &index);
            _ = c.FcPatternGetBool(font, c.FC_COLOR, 0, &color);
            const index_in_catalog = self.sources.len;
            if (index_in_catalog == 1 << 16) return error.TooManyFonts;
            if (color != 0) try self.colors.append(alloc, @intCast(index_in_catalog));
            self.sources.ptr[index_in_catalog] = .{ .file = file, .index = index, .charset = charset.?, .color = color != 0 };
            self.sources.len += 1;
            self.next_pattern += 1;
            return true;
        }
        return false;
    }

    // Tests that compare the resolved face against the complete ordered set.
    pub fn loadAll(self: *Catalog) !void {
        while (try self.loadNext()) {}
    }

    fn colorFace(self: *Catalog, points: []const u32) !?u16 {
        for (self.colors.items) |i| if (self.sources[i].covers(points, false)) return i;
        while (try self.loadNext()) {
            const i = self.sources.len - 1;
            if (self.sources[i].color and self.sources[i].covers(points, false)) return @intCast(i);
        }
        return null;
    }

    pub fn deinit(self: *Catalog) void {
        for (self.pages) |ways| {
            for (ways) |slot| if (slot) |page| alloc.destroy(page);
        }
        if (self.clusters) |slots| alloc.destroy(slots);
        if (self.alternatives) |slots| {
            for (slots) |*list| list.matches.deinit(alloc);
            alloc.destroy(slots);
        }
        self.colors.deinit(alloc);
        alloc.free(self.sources.ptr[0..@intCast(self.set.nfont)]);
        c.FcFontSetDestroy(self.set);
    }

    // HarfBuzz's Thai and Lao preprocessor always replaces SARA AM with
    // NIKHAHIT and SARA AA, even if the font maps SARA AM. This isn't a
    // canonical decomposition. Probe the actual required glyphs but leave
    // the original spelling to HB for tone reordering and cluster indices.
    pub fn resolveThai(self: *Catalog, cluster: []const u32, prefer_color: bool) !u16 {
        const first = for (cluster, 0..) |cp, i| {
            if (cp == 0x0e33 or cp == 0x0eb3) break i;
        } else return self.resolve(cluster, prefer_color);
        var scratch: [2 * cell_limit]u32 = undefined;
        const text = if (cluster.len <= cell_limit) &scratch else try alloc.alloc(u32, cluster.len * 2);
        defer if (cluster.len > cell_limit) alloc.free(text);
        @memcpy(text[0..first], cluster[0..first]);
        var n = first;
        for (cluster[first..]) |cp| {
            if (cp == 0x0e33 or cp == 0x0eb3) {
                text[n] = cp + (0x0e4d - 0x0e33);
                n += 1;
                text[n] = cp - 1;
            } else text[n] = cp;
            n += 1;
        }
        return self.resolve(text[0..n], prefer_color);
    }

    pub fn resolve(self: *Catalog, cluster: []const u32, prefer_color: bool) !u16 {
        // Bare bases with selectors share direct cmap coverage. Keep a
        // selector on a stack: it can suppress decomposition of earlier
        // accents, so the plain stack need not use the same fallback.
        var end = cluster.len;
        while (end > 1 and ignorable(cluster[end - 1])) : (end -= 1) {
            if (end > 2 and variationSelector(cluster[end - 1])) break;
        }
        const points = cluster[0..end];
        // Ordinary text hits need only the coverage page. Keep the more
        // expensive results (including color, decomposition and missing
        // glyphs) separate: none proves direct text coverage for a mark.
        if (points.len == 1 and !prefer_color) {
            if (ignorable(points[0])) {
                // No cmap requirement. Keep bidi and join controls in the
                // shaping input without allocating or displacing a cluster.
                if (!self.sources[0].color) return 0;
            } else if (try self.textFace(points[0], no_face)) |face| return face;
        } else if (points.len == 2 and !prefer_color and
            try self.textFace(points[1], 1) != null and try self.textFace(points[0], 1) != null)
        {
            // One primary page covers an entire block of accents. Probe
            // the mark first; do not walk any fallback or claim that two
            // different first matches prove one usable cluster face.
            return 0;
        }
        if (points.len > cluster_limit) return self.find(points, prefer_color);
        // Consecutive single emoji fill distinct slots. Fold in the page
        // so the corresponding offsets of adjacent blocks don't collide.
        const hash = if (points.len == 1)
            points[0] ^ (points[0] >> 8) ^ @as(u32, @intFromBool(prefer_color))
        else
            std.hash.Wyhash.hash(@intFromBool(prefer_color), std.mem.sliceAsBytes(points));
        const entry = try cacheSlot(Cluster, &self.clusters, hash);
        const text = entry.points[0..points.len];
        if (entry.len == points.len and entry.color == prefer_color and std.mem.eql(u32, points, text)) return entry.face;
        const face = try self.find(points, prefer_color);
        @memcpy(text, points);
        entry.len = @intCast(points.len);
        entry.color = prefer_color;
        entry.face = face;
        return entry.face;
    }

    // A discovered match limits all further probes, even when a page is
    // already populated beyond it. Never use the growing slice as a sentinel.
    const no_face = std.math.maxInt(usize);

    fn textFace(self: *Catalog, cp: u32, limit: usize) !?u16 {
        const ways = &self.pages[(cp >> 8) % self.pages.len];
        if (ways[0] == null or ways[0].?.base != cp & ~@as(u32, 255)) {
            const page = ways[1] orelse blk: {
                const fresh = try alloc.create(Page);
                fresh.base = 0xffffffff;
                break :blk fresh;
            };
            ways[1] = ways[0];
            ways[0] = page;
        }
        return ways[0].?.lookup(self, cp, limit);
    }

    const Skipped = struct {
        input: []const u32,
        starter: u32,
        marks: []const u32 = &.{},
        previous: c.hb_unicode_combining_class_t = 0,
        first_join: u32 = 0,

        // After a skipped mark, the rest of the chain depends on the
        // face. Only an unconsumed mark blocks the next composition. A
        // second gap can therefore occur even after a successful join.
        fn retained(self: Skipped, source: *const Source) bool {
            // A face with the first composite takes that branch instead.
            if (self.first_join != 0 and c.FcCharSetHasChar(source.charset, self.first_join) != 0) return false;
            if (self.input.len != 0 and !source.keepsStarter(self.input)) return false;
            if (self.marks.len == 0) return true;
            const unicode = c.hb_unicode_funcs_get_default();
            var previous = self.previous;
            var starter = self.starter;
            for (self.marks, 0..) |mark, i| {
                const cc = c.hb_unicode_combining_class(unicode, mark);
                if (cc == 0) return starter != self.starter and source.covers(self.marks[i..], false);
                var combined: u32 = undefined;
                if (cc > previous and composeForCoverage(unicode, starter, mark, &combined) and
                    c.FcCharSetHasChar(source.charset, combined) != 0)
                {
                    starter = combined;
                } else {
                    if (!ignorable(mark) and c.FcCharSetHasChar(source.charset, mark) == 0) return false;
                    previous = cc;
                }
            }
            // The literal spelling was checked separately. In particular,
            // coverage of every mark alone doesn't prove a missing starter.
            return starter != self.starter;
        }
    };

    // Marks left on the starter need not block a later composition. Keep
    // every skipped mark in the coverage probe, without copying mark stacks.
    // The composed character is required too, even if it isn't the final one.
    fn acrossMarks(self: *Catalog, input: []const u32, starter: u32, required: []const u32, marks: []const u32, limit: usize) !usize {
        const unicode = c.hb_unicode_funcs_get_default();
        var previous = c.hb_unicode_combining_class(unicode, marks[0]);
        if (previous == 0 or (starter >= 0x300 and MarkRun.mark(starter))) return limit;
        for (marks[1..], 1..) |cp, i| {
            const cc = c.hb_unicode_combining_class(unicode, cp);
            if (cc == 0) break;
            defer previous = cc;
            if (cc <= previous) continue;
            var combined: u32 = undefined;
            if (!composeForCoverage(unicode, starter, cp, &combined)) continue;
            // Before this point no later mark could have composed. Use
            // that common prefix for one ordered search, not one per
            // possible chain. A final accent has only one possible join.
            var skipped: Skipped = .{ .input = input, .starter = starter, .previous = previous };
            if (!composeForCoverage(unicode, starter, marks[0], &skipped.first_join)) skipped.first_join = 0;
            if (i + 1 == marks.len)
                return self.matchText(&.{ required, marks[0..i], &.{combined} }, limit, skipped);
            skipped.marks = marks[i..];
            return self.matchText(&.{ required, marks[0..i] }, limit, skipped);
        }
        return limit;
    }

    // A complete text face cannot precede the first match for any required
    // mark. In particular, an unsupported mark shouldn't cost a full scan
    // of the untrimmed Fontconfig set for each different base letter.
    fn matchText(self: *Catalog, parts: []const []const u32, limit: usize, skipped: ?Skipped) !usize {
        var start: usize = 0;
        var anchor: ?u32 = null;
        var same = true;
        for (parts) |part| {
            for (part, 0..) |cp, i| {
                if ((i > 0 and cp == part[i - 1]) or ignorable(cp)) continue;
                const face = (try self.textFace(cp, limit)) orelse return limit;
                if (anchor != null and face != start) same = false;
                if (anchor == null or face > start) {
                    start = face;
                    anchor = cp;
                }
            }
        }
        // The coverage pages already proved this is a complete match.
        if (same and anchor != null and skipped == null) return start;
        var i = start;
        var cursor: usize = 0;
        while (i < limit) {
            if (i == self.sources.len and !try self.loadNext()) break;
            const source = &self.sources[i];
            if (!source.color) {
                for (parts) |part| {
                    if (!source.covers(part, false)) break;
                } else if (skipped == null or skipped.?.retained(source)) return i;
            }
            const cp = anchor orelse {
                i += 1;
                continue;
            };
            i = try self.nextAlternative(cp, start, &cursor, limit) orelse break;
        }
        return limit;
    }

    fn nextAlternative(self: *Catalog, cp: u32, first: usize, cursor: *usize, limit: usize) !?usize {
        if (first + 1 >= limit or first + 1 == self.set.nfont) return null;
        const list = try cacheSlot(Alternatives, &self.alternatives, cp ^ (cp >> 8));
        if (list.scanned == 0 or list.point != cp) {
            list.point = cp;
            list.scanned = first + 1;
            list.matches.clearRetainingCapacity();
        }
        return list.next(self, cursor, limit);
    }

    // HarfBuzz can decompose each character, not just the starter (e.g.
    // U+0344 becomes diaeresis and acute). Find a lower bound per character
    // without building the product of every possible intermediate form.
    fn decomposed(self: *Catalog, points: []const u32, limit: usize) !?u16 {
        const unicode = c.hb_unicode_funcs_get_default();
        var prefix: [c.HB_UNICODE_MAX_DECOMPOSITION_LEN]u32 = undefined;
        var first: usize = 0;
        var anchor: ?u32 = null;
        // After literal matches fail, let the marks choose a face even
        // if it lacks their blank base. A variation selector bypasses
        // this fallback just as it bypasses canonical decomposition.
        var run: MarkRun = .{};
        const blank = points.len > 1 and fallbackSpace(points[0]) and !run.selected(points, 0);
        const required = points[@intFromBool(blank)..];
        var expands = blank;
        for (required, 0..) |cp, i| {
            if ((i > 0 and cp == required[i - 1]) or ignorable(cp)) continue;
            // A singleton has already exhausted its direct coverage page.
            var best: usize = if (points.len == 1) limit else (try self.textFace(cp, limit)) orelse limit;
            var start = prefix.len - 1;
            prefix[start] = cp;
            var base: u32 = undefined;
            var mark: u32 = undefined;
            var expandable = false;
            while (decomposeForCoverage(unicode, prefix[start], &base, &mark)) {
                expandable = true;
                if (best == 0) break;
                if (mark != 0) {
                    prefix[start] = mark;
                    start -= 1;
                }
                prefix[start] = base;
                if (!hangulSyllable(base)) best = try self.matchText(&.{prefix[start..]}, best, null);
            }
            if (best == limit) return null;
            if (points.len == 1) return @intCast(best);
            expands = expands or expandable;
            // Only a non-decomposable scalar is mandatory in every
            // spelling. Its first direct match must equal our lower
            // bound to share the same alternatives list as matchText.
            if (best > first) {
                first = best;
                anchor = null;
            }
            if (best == first and !expandable) anchor = cp;
        }
        // No alternative to the direct forms already checked above.
        if (!expands) return null;
        const end = @min(limit, self.sources.len);
        var index = first;
        var cursor: usize = 0;
        while (index < end) {
            const source = &self.sources[index];
            if (!source.color and source.covers(required, true)) return @intCast(index);
            index = if (anchor) |cp| try self.nextAlternative(cp, first, &cursor, end) orelse break else index + 1;
        }
        return null;
    }

    fn find(self: *Catalog, points: []const u32, prefer_color: bool) error{ OutOfMemory, TooManyFonts }!u16 {
        if (prefer_color) {
            if (try self.colorFace(points)) |face| return face;
        }
        if (points.len == 1 and !ignorable(points[0])) {
            if (prefer_color) {
                if (try self.textFace(points[0], no_face)) |face| return face;
            } else {
                // resolve already exhausted the text coverage page.
                for (self.colors.items) |i| if (self.sources[i].covers(points, false)) return i;
            }
            return (try self.decomposed(points, no_face)) orelse 0;
        }
        // A canonically equivalent accent such as U+0341 needn't force
        // the entire cell into a later face with a literal cmap entry.
        if (!self.sources[0].color) {
            if (self.sources[0].covers(points, true)) return 0;
            // Check complete compositions before searching every installed
            // face for a missing standalone accent or Hangul Jamo.
            if (points.len == 2 or (points.len == 3 and points[1] >= 0x1161 and points[1] <= 0x1175)) {
                var composed: u32 = undefined;
                if (composePrefix(c.hb_unicode_funcs_get_default(), points[0], points[1..], &composed) == points.len - 1 and
                    c.FcCharSetHasChar(self.sources[0].charset, composed) != 0 and self.sources[0].keepsStarter(points)) return 0;
            }
        }
        var alternate: usize = no_face;
        var best = try self.compositions(points, &.{}, no_face, prefer_color, &alternate);
        if (best != 0 and points.len > 1) {
            best = if (points.len <= cell_limit) try self.recomposed(points, best) else try self.intermediate(points, best);
        }
        if (best != no_face) return @intCast(best);
        if (alternate != no_face) return @intCast(alternate);
        if (try self.decomposed(points, no_face)) |face| return face;
        // No full coverage: keep the base glyph, even if marks are missing.
        return if (points.len > 1) try self.resolve(points[0..1], prefer_color) else 0;
    }

    const cell_limit = 1 + vt.page.grapheme_max_len;
    // Allow a full starter decomposition and two scalars per accent
    // (U+0344 expands to diaeresis and acute). HarfBuzz limits only the
    // reordering pass, not decomposition or subsequent composition.
    const expanded_limit = c.HB_UNICODE_MAX_DECOMPOSITION_LEN + 2 * vt.page.grapheme_max_len;
    const max_marks = 32;

    fn lessCombining(unicode: ?*c.hb_unicode_funcs_t, a: u32, b: u32) bool {
        return c.hb_unicode_combining_class(unicode, a) < c.hb_unicode_combining_class(unicode, b);
    }

    // Reorder after decomposition, independently for each spelling. A
    // short run may expand past the sort limit. Class zero (including
    // CGJ) ends the only run that can compose with this starter.
    fn orderMarks(unicode: ?*c.hb_unicode_funcs_t, points: []const u32, scratch: *[expanded_limit]u32) []const u32 {
        if (points.len < 3 or points.len > scratch.len) return points;
        var previous: c.hb_unicode_combining_class_t = 0;
        var ordered = true;
        var end: usize = 1;
        while (end < points.len) : (end += 1) {
            const cc = c.hb_unicode_combining_class(unicode, points[end]);
            if (cc == 0) break;
            if (end > max_marks) return points;
            if (cc < previous) ordered = false;
            previous = cc;
        }
        if (ordered) return points;
        @memcpy(scratch[0..points.len], points);
        std.sort.insertion(u32, scratch[1..end], unicode, lessCombining);
        return scratch[0..points.len];
    }

    // A decomposed accent may join the starter, or a new accent may sort
    // ahead of one from a decomposed starter (é + dot below -> ẹ + acute).
    // HB only takes a decomposition when *all* its component glyphs exist,
    // even if a subsequent composition will consume one of them.
    fn recomposed(self: *Catalog, points: []const u32, limit: usize) !usize {
        const unicode = c.hb_unicode_funcs_get_default();
        var text: [expanded_limit]u32 = undefined;
        var required: [text.len]u32 = undefined;
        var n: usize = 0;
        var need: usize = 0;
        var starter_parts: usize = 0;
        var alias: u32 = 0;
        var run: MarkRun = .{};
        for (points, 0..) |cp, i| {
            const start = n;
            var base = cp;
            var mark: u32 = undefined;
            while (decomposeForCoverage(unicode, base, &base, &mark)) {
                if (run.selected(points, i)) {
                    base = cp;
                    break;
                }
                if (mark == 0) {
                    if (i == 0 and n == 0) alias = base;
                    continue;
                }
                if (n == text.len or c.hb_unicode_combining_class(unicode, mark) == 0) return self.intermediate(points, limit);
                text[n] = mark;
                n += 1;
            }
            if (n == text.len) return self.intermediate(points, limit);
            text[n] = base;
            n += 1;
            if (base != cp) {
                std.mem.reverse(u32, text[start..n]);
                @memcpy(required[need..][0 .. n - start], text[start..n]);
                need += n - start;
                if (i == 0) starter_parts = need;
            }
        }
        if (need == 0) return limit;
        var best = limit;
        // HB decides whether to expand each character separately. A face
        // unable to expand the starter can still decompose a later accent
        // and compose it with the original starter (â + U+0341 -> ấ).
        if (starter_parts != 0 and starter_parts < need) {
            const original = text[starter_parts - 1];
            text[starter_parts - 1] = points[0];
            best = try self.compositions(text[starter_parts - 1 .. n], required[starter_parts..need], best, false, null);
            if (best == 0) return 0;
            text[starter_parts - 1] = original;
        }
        // A canonical singleton can stop at its mapped intermediate
        // before a further decomposition fails. For example, a face with
        // Å and Ǻ can shape ANGSTROM SIGN + acute without A or a ring.
        if (alias != 0 and starter_parts > 1) {
            const last = starter_parts - 1;
            const original = text[last];
            text[last] = alias;
            required[last] = alias;
            best = try self.compositions(text[last..n], required[last..need], best, false, null);
            if (best == 0) return 0;
            text[last] = original;
            required[last] = original;
        }
        best = try self.compositions(text[0..n], required[0..need], best, false, null);
        return self.intermediate(points, best);
    }

    fn intermediate(self: *Catalog, points: []const u32, best: usize) !usize {
        // A face may support an intermediate decomposition (â + acute)
        // without the fully expanded starter (a + circumflex + acute).
        // A later literal match must not hide it. The primary was already
        // checked, and find handles an unbounded miss.
        if (best > 1 and best != no_face) {
            if (try self.decomposed(points, best)) |face| return face;
        }
        return best;
    }

    fn compositions(self: *Catalog, spelling: []const u32, components: []const u32, limit: usize, prefer_color: bool, alternate: ?*usize) !usize {
        // HarfBuzz may stop after an intermediate composition (e.g. â +
        // acute instead of ấ). Compare every covered prefix plus its entire
        // suffix, keeping catalog order across all those representations.
        const unicode = c.hb_unicode_funcs_get_default();
        var scratch: [expanded_limit]u32 = undefined;
        const points = orderMarks(unicode, spelling, &scratch);
        var composites: [expanded_limit + c.HB_UNICODE_MAX_DECOMPOSITION_LEN]u32 = undefined;
        @memcpy(composites[0..components.len], components);
        composites[components.len] = points[0];
        var count: usize = components.len + 1;
        var best = limit;
        var prefix: usize = 1;
        // The required components may belong to a later mark alone.
        const input: []const u32 = if (points[0] >= 128 and !hangulSyllable(points[0])) points else &.{};
        while (true) {
            const suffix = points[prefix..];
            const skipped: ?Skipped = if (prefix > 1 and input.len != 0) .{ .input = input, .starter = points[0] } else null;
            best = try self.matchText(&.{ composites[0..count], suffix }, best, skipped);
            if (best == 0) return 0;
            if (suffix.len > 1) {
                const required = composites[0..if (prefix == 1) components.len else count];
                best = try self.acrossMarks(input, composites[count - 1], required, suffix, best);
                if (best == 0) return 0;
            }
            if (alternate != null and best == no_face and (!prefer_color or prefix > 1)) {
                for (self.colors.items) |i| {
                    if (i >= alternate.?.*) break;
                    const source = &self.sources[i];
                    if (source.covers(composites[0..count], false) and source.covers(suffix, false) and
                        (skipped == null or skipped.?.retained(source)))
                    {
                        alternate.?.* = i;
                        break;
                    }
                }
            }
            if (suffix.len == 0) break;
            var next: u32 = undefined;
            const consumed = composePrefix(unicode, composites[count - 1], suffix, &next);
            if (consumed == 0) break;
            // HarfBuzz recomposes marks one at a time, and only if the
            // font maps the resulting glyph. A face with ấ but no â can't
            // compose a + circumflex + acute.
            if (prefix > 1) count += 1;
            prefix += consumed;
            composites[count - 1] = next;
        }
        return best;
    }
};

test "paged singleton coverage preserves ordered text and emoji fallback across collisions" {
    var cat = try Catalog.init(0);
    defer cat.deinit();
    try cat.loadAll();
    // Cover different bit positions, missing characters, overlapping fonts
    // and three pages which alias in the same two-way bucket.
    for ([_]u32{ 'A', 'é', '中', '文', 0x4eff, 0xceff, 0x4eff, 0x14eff, 0xceff, 0x4e00, 0x4e1f, 0x4e20, 0x10ffff, '❤', '👩' }) |cp| {
        for ([_]bool{ false, true }) |color| {
            var expected: ?u16 = null;
            for (cat.sources, 0..) |source, i| {
                if (c.FcCharSetHasChar(source.charset, cp) == 0) continue;
                if (expected == null or source.color == color) expected = @intCast(i);
                if (source.color == color) break;
            }
            try std.testing.expectEqual(expected orelse 0, try cat.resolve(&.{cp}, color));
        }
    }
    const base = try cat.resolve(&.{'A'}, false);
    for ([_]u32{ 0x061c, 0x200e, 0x2066, 0xfeff, 0xe007f }) |control| {
        try std.testing.expectEqual(base, try cat.resolve(&.{ 'A', control }, false));
    }
}

// Exercise the real lazy pattern decoder with controlled coverage. In
// particular, color indices and page cursors must belong to this exact set.
fn testCatalog(coverage: []const []const u32) !Catalog {
    // These patterns only participate in coverage lookup. FC_FILE is an
    // opaque identity here; no font file is opened or needs to be installed.
    const set = c.FcFontSetCreate() orelse return error.OutOfMemory;
    errdefer c.FcFontSetDestroy(set);
    for (coverage) |chars| {
        const charset = c.FcCharSetCreate() orelse return error.OutOfMemory;
        defer c.FcCharSetDestroy(charset);
        for (chars) |cp| try std.testing.expect(c.FcCharSetAddChar(charset, cp) != 0);
        const pattern = c.FcPatternCreate() orelse return error.OutOfMemory;
        errdefer c.FcPatternDestroy(pattern);
        if (c.FcPatternAddString(pattern, c.FC_FILE, "coverage") == 0 or
            c.FcPatternAddCharSet(pattern, c.FC_CHARSET, charset) == 0 or
            c.FcFontSetAdd(set, pattern) == 0) return error.FontConfig;
    }
    return Catalog.fromSet(set);
}

test "a bounded alternate probe leaves the next fallback reachable" {
    var cat = try testCatalog(&.{ &.{'a'}, &.{ 'a', 0x301 }, &.{ 'á', 0x304 } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'a', 0x301 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'a', 0x301, 0x304 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{'á'}, false));
}

test "rare mark alternatives preserve order across changing bases and bounded probes" {
    var cat = try testCatalog(&.{ &.{ 'a', 'b', 'c', 'd' }, &.{0x30d}, &.{ 'b', 0x30d }, &.{ 'c', 0x30d }, &.{ 'a', 0x30d } });
    defer cat.deinit();
    try std.testing.expectEqual(3, try cat.resolve(&.{ 'c', 0x30d }, false));
    try std.testing.expectEqual(2, try cat.matchText(&.{&.{ 'c', 0x30d }}, 2, null));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'b', 0x30d }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'd', 0x30d }, false));
    try std.testing.expectEqual(4, try cat.resolve(&.{ 'a', 0x30d }, false));
}

test "canonical alternatives share the direct mark order without skipping intermediate spellings" {
    var cat = try testCatalog(&.{ &.{ 'a', 0x301 }, &.{0x30d}, &.{ 'e', 0x301 }, &.{ 'a', 0x301, 0x30d }, &.{ 'e', 0x301, 0x30d }, &.{ 'é', 0x30d } });
    defer cat.deinit();
    try std.testing.expectEqual(3, try cat.resolve(&.{ 'a', 0x301, 0x30d }, false));
    try std.testing.expectEqual(4, try cat.resolve(&.{ 'é', 0x30d }, false));
    try std.testing.expectEqual(3, try cat.resolve(&.{ 'á', 0x30d }, false));
    try std.testing.expectEqual(4, try cat.resolve(&.{ 'e', 0x301, 0x30d }, false));
}

test "a long marked cell keeps short reorder runs and earlier canonical coverage" {
    var cat = try testCatalog(&.{ &.{'a'}, &.{ 'á', 'ạ', 0x323, 0x30d }, &.{ 'ạ', 'â', 0x301, 0x30d }, &.{ 'ấ', 0x30d } });
    defer cat.deinit();
    const suffix = @as([33]u32, @splat(0x30d));
    const accented = [_]u32{ 'a', 0x301, 0x323, 0x34f } ++ suffix;
    try std.testing.expectEqual(2, try cat.resolve(&accented, false));
    const stacked = [_]u32{'ấ'} ++ suffix;
    try std.testing.expectEqual(2, try cat.resolve(&stacked, false));
}

test "long accent stacks still recompose but never reorder past the HarfBuzz limit" {
    const tail = @as([33]u32, @splat(0x30d));
    var cat = try testCatalog(&.{ &.{'e'}, &.{ 'é', 0x301, 0x30d }, &.{ 'e', 0x341, 0x30d } });
    defer cat.deinit();
    const stacked = [_]u32{ 'e', 0x341 } ++ tail;
    const separated = [_]u32{ 'e', 0x341, 0x34f } ++ tail;
    try std.testing.expectEqual(1, try cat.resolve(&stacked, false));
    try std.testing.expectEqual(1, try cat.resolve(&separated, false));

    var ordered = try testCatalog(&.{ &.{'e'}, &.{ 'ẹ', 0x301, 0x30d }, &.{ 'e', 0x341, 0x323, 0x30d } });
    defer ordered.deinit();
    // The dot can compose with e only when sorted ahead of the acute.
    const unsorted = [_]u32{ 'e', 0x341, 0x323 } ++ tail;
    try std.testing.expectEqual(1, try ordered.resolve(unsorted[0..3], false));
    try std.testing.expectEqual(2, try ordered.resolve(&unsorted, false));

    // U+0344 takes the run from 32 to 33 marks. Sorting the original
    // spelling first would incorrectly put the dot before the diaeresis.
    var expanded = try testCatalog(&.{ &.{'e'}, &.{ 'ẹ', 0x308, 0x301, 0x30d }, &.{ 'e', 0x344, 0x323, 0x30d } });
    defer expanded.deinit();
    const boundary = [_]u32{ 'e', 0x344, 0x323 } ++ @as([30]u32, @splat(0x30d));
    try std.testing.expectEqual(1, try expanded.resolve(boundary[0 .. boundary.len - 1], false));
    try std.testing.expectEqual(2, try expanded.resolve(&boundary, false));
}

test "canonical accent spellings stay in the primary face even with a literal fallback" {
    var cat = try testCatalog(&.{ &.{ 'e', 0x301, 0x308 }, &.{ 'e', 0x341, 0x344, 0x323 } });
    defer cat.deinit();
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'e', 0x341 }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'e', 0x344 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'e', 0x344, 0x323 }, false));
}

test "fallback can decompose both the starter and later marks without dropping coverage" {
    var cat = try testCatalog(&.{ &.{'é'}, &.{ 'e', 0x301 }, &.{ 'e', 0x301, 0x308 } });
    defer cat.deinit();
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'é', 0x344 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'é', 0x341 }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'é', 0x344, 0x30d }, false));
}

test "decomposition can expose a different usable composition without losing required glyphs" {
    var cat = try testCatalog(&.{ &.{ 'e', 'a' }, &.{ 'ẹ', 'é', 'ä', 0x301 }, &.{ 'e', 'ẹ', 0x301, 'ä', 0x308 }, &.{ 'é', 0x323, 'a', 0x344 } });
    defer cat.deinit();
    // The first fallback has the final glyphs but cannot decompose é or
    // U+0344. It *can* decompose U+0341 into an acute before composition.
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'é', 0x323 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'a', 0x344 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'e', 0x341 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'e', 0x34f, 0x341 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'e', 0x301, 0x34f, 0x341 }, false));
}

test "canonical singletons can compose from a mapped intermediate but not skip it" {
    var cat = try testCatalog(&.{ &.{ 'Ǻ', 0x30d }, &.{ 'Å', 'Ǻ', 0x30d }, &.{ 'Å', 0x301, 0x30d } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'Å', 0x301 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'Å', 0x301, 0x30d }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'Å', 0x301, 0xfe00 }, false));
}

test "an unexpanded starter can compose with a separately decomposed accent" {
    var cat = try testCatalog(&.{ &.{'ấ'}, &.{ 'ấ', 0x301 }, &.{ 'â', 0x341 } });
    defer cat.deinit();
    // The first face has the composite but lacks the acute required
    // to decompose U+0341. The second can compose without mapping â.
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'â', 0x341 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'â', 0x341, 0xfe0e }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'â', 0x301 }, false));
}

test "variation selectors suppress decomposition only on their own mark run" {
    var cat = try testCatalog(&.{ &.{ 'e', 0x301, 0x30d, 'x' }, &.{ 'é', 'e', 0x341, 0x30d, 'x' } });
    defer cat.deinit();
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'e', 0x341 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'e', 0x341, 0xfe0e }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'e', 0xe0100, 0x341 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'é', 0x30d, 0xfe0f }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'é', 0x30d, 0x200d, 'x', 0xfe0e }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'e', 0x341 }, false));
}

test "a repeated starter cannot inherit decomposition across a variation boundary" {
    var cat = try testCatalog(&.{ &.{ 'e', 0x301 }, &.{'é'} });
    defer cat.deinit();
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'é', 'é' }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'é', 'é', 0xfe00 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'é', 'é', 0xe0100 }, false));
}

test "an intermediate canonical spelling beats a later literal fallback for a marked cell" {
    var cat = try testCatalog(&.{ &.{'x'}, &.{ 'â', 0x301, 0x30d }, &.{ 'ấ', 0x30d } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'ấ', 0x30d }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'ấ', 0x30d, 0xfe0e }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{'ấ'}, false));
}

test "a composed base still needs coverage for its remaining marks" {
    var cat = try testCatalog(&.{ &.{'e'}, &.{ 'é', 0x30d } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'e', 0x301, 0x30d }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'e', 0x301, 0x30e }, false));
}

test "a lower combining class permits composition but equal classes and join controls block it" {
    var cat = try testCatalog(&.{ &.{'e'}, &.{ 'é', 0x316, 0x30d }, &.{ 'e', 0x316, 0x301, 0x30d } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'e', 0x316, 0x301 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'e', 0x30d, 0x301 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'e', 0x316, 0x34f, 0x301 }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'e', 0x316, 0x301, 0x30e }, false));
}

test "a skipped lower mark allows successive compositions but each intermediate must exist" {
    var cat = try testCatalog(&.{ &.{'a'}, &.{ 'ấ', 0x316 }, &.{ 'â', 'ấ', 0x316 }, &.{ 'a', 0x316, 0x302, 0x301 } });
    defer cat.deinit();
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'a', 0x316, 0x302, 0x301 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'a', 0x302, 0x316, 0x301 }, false));
    try std.testing.expectEqual(3, try cat.resolve(&.{ 'a', 0x316, 0x302, 0x34f, 0x301 }, false));
}

test "multiple intervening marks keep the last unconsumed class and the actual composite" {
    var cat = try testCatalog(&.{ &.{'o'}, &.{ 0x334, 'ớ', 0x316 }, &.{ 0x334, 'ơ', 0x316, 'ớ' }, &.{ 'o', 0x334, 0x31b, 0x316, 0x301, 0x30d } });
    defer cat.deinit();
    // Overlay (1) and grave below (220) remain. Horn (216) and acute
    // (230) must each combine, and both intermediate glyphs must exist.
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'o', 0x334, 0x31b, 0x316, 0x301 }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'o', 0x301, 0x316, 0x31b, 0x334 }, false));
    try std.testing.expectEqual(3, try cat.resolve(&.{ 'o', 0x334, 0x31b, 0x316, 0x34f, 0x301 }, false));
    try std.testing.expectEqual(3, try cat.resolve(&.{ 'o', 0x334, 0x31b, 0x316, 0x301, 0x30d }, false));
}

test "out-of-order accents select the same usable fallback without crossing a joiner" {
    var cat = try testCatalog(&.{ &.{'a'}, &.{ 'á', 'ạ', 0x323 }, &.{ 'ạ', 0x301 } });
    defer cat.deinit();
    // The dot below sorts before the acute. The first fallback would
    // compose ạ and then have no glyph for the remaining acute accent.
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'a', 0x301, 0x323 }, false));
    const controls = [_]u32{ 'a', 0x301, 0x323 } ++ @as([32]u32, @splat(0x34f));
    try std.testing.expectEqual(2, try cat.resolve(&controls, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'a', 0x323, 0x301 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'a', 0x301, 0x34f, 0x323 }, false));
}

test "an available earlier composition replaces the starter before later marks" {
    var cat = try testCatalog(&.{ &.{'a'}, &.{ 'á', 'ạ', 0x323 }, &.{ 'á', 0x323 } });
    defer cat.deinit();
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'a', 0x323, 0x301 }, false));
}

test "a partially composed base with the remaining accent beats a later fully composed face" {
    var cat = try testCatalog(&.{ &.{'a'}, &.{ 'â', 0x301 }, &.{'ấ'} });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'a', 0x302, 0x301 }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 'a', 0x302, 0x300 }, false));
}

test "an unusable final composite cannot displace a face covering the decomposed marks" {
    var cat = try testCatalog(&.{ &.{'ấ'}, &.{ 'a', 0x302, 0x301 } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'a', 0x302, 0x301 }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{'ấ'}, false));
}

test "a decomposed starter cannot jump straight to the final composite" {
    // The first face can expand â but cannot reassemble it. The acute
    // would be left unsupported, even though this face has the final ấ.
    var cat = try testCatalog(&.{ &.{ 'a', 0x302, 'ấ', 0x316 }, &.{ 'â', 0x301, 0x316 } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'â', 0x301 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'â', 0x316, 0x301 }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{'ấ'}, false));
    // Without a usable decomposition, HB keeps the original codepoint
    // for composition even if it has no standalone glyph.
    var direct = try testCatalog(&.{ &.{'ấ'}, &.{ 'â', 0x301 } });
    defer direct.deinit();
    try std.testing.expectEqual(0, try direct.resolve(&.{ 'â', 0x301 }, false));
}

test "a mapped Greek starter cannot recompose through a missing intermediate" {
    // U+1F04 expands to alpha + psili + acute. Without U+1F00, HB
    // cannot rebuild U+1F04 to combine it with the ypogegrammeni.
    var cat = try testCatalog(&.{ &.{ 0x03b1, 0x0313, 0x0301, 0x1f04, 0x1f84 }, &.{ 0x1f04, 0x0345 } });
    defer cat.deinit();
    try std.testing.expectEqual(0, try cat.resolve(&.{0x1f04}, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 0x1f04, 0x0345 }, false));
    // With no decomposition, the mapped starter survives for composition.
    try std.testing.expectEqual(0, try cat.resolve(&.{ 0x1f04, 0x0345, 0xfe00 }, false));
}

test "Indic letters kept intact by the shaper need literal coverage alongside their marks" {
    const letters = [_]u32{ 0x0931, 0x09dc, 0x09dd, 0x0b94 };
    const components = [_]u32{ 0x0930, 0x093c, 0x09a1, 0x09a2, 0x09bc, 0x0b92, 0x0bd7 };
    const marks = [_]u32{ 0x093f, 0x09bf, 0x0301 };
    var cat = try testCatalog(&.{ &(components ++ marks), &(letters ++ marks) });
    defer cat.deinit();
    for (letters, [_]u32{ 0x093f, 0x09bf, 0x09bf, 0x0301 }) |letter, mark| {
        try std.testing.expectEqual(1, try cat.resolve(&.{ letter, mark }, false));
    }
}

test "Bengali YYA recomposes through a lower mark but not a join control" {
    const ya = 0x09af;
    const nukta = 0x09bc;
    const yya = 0x09df;
    var cat = try testCatalog(&.{ &.{ya}, &.{ yya, 0x334 }, &.{ ya, nukta, 0x334, 0x301 } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ ya, nukta }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ ya, 0x334, nukta }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ ya, 0x34f, nukta }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ ya, nukta, 0x301 }, false));
}

test "split vowel signs and Kirat Rai letters do not fall back to an unusable NFC glyph" {
    const pairs = [_][3]u32{
        .{ 0x09c7, 0x09be, 0x09cb }, // Bengali
        .{ 0x0bc6, 0x0bbe, 0x0bca }, // Tamil
        .{ 0x0dd9, 0x0dca, 0x0dda }, // Sinhala
        .{ 0x16d63, 0x16d67, 0x16d69 }, // Kirat Rai
    };
    for (pairs) |pair| {
        var cat = try testCatalog(&.{ &.{ pair[2], 0x301 }, &.{ pair[0], pair[1], 0x301 } });
        defer cat.deinit();
        try std.testing.expectEqual(1, try cat.resolve(pair[0..2], false));
        try std.testing.expectEqual(1, try cat.resolve(&.{ pair[0], pair[1], 0x301 }, false));
        try std.testing.expectEqual(0, try cat.resolve(pair[2..], false));
    }
}

test "Thai and Lao SARA AM need both preprocessed glyphs alongside the base and tone" {
    for ([_]u32{ 0, 0x80 }) |offset| {
        const base = 0x0e14 + offset;
        const tone = 0x0e48 + offset;
        const am = 0x0e33 + offset;
        const aa = 0x0e32 + offset;
        const nikhahit = 0x0e4d + offset;
        var cat = try testCatalog(&.{ &.{ base, tone, am, aa }, &.{ aa, nikhahit }, &.{ base, aa, nikhahit }, &.{ base, tone, aa, nikhahit } });
        defer cat.deinit();
        try std.testing.expectEqual(1, try cat.resolveThai(&.{am}, false));
        try std.testing.expectEqual(2, try cat.resolveThai(&.{ base, am }, false));
        try std.testing.expectEqual(3, try cat.resolveThai(&.{ base, tone, am }, false));
        try std.testing.expectEqual(0, try cat.resolveThai(&.{ base, tone }, false));
    }
}

test "Hangul Jamo need a complete syllable or all the original letters" {
    const l = 0x1100;
    const v = 0x1161;
    const t = 0x11a8;
    const archaic = 0xd7cb;
    var cat = try testCatalog(&.{ &.{ '가', t, archaic }, &.{'각'}, &.{ l, v, t, archaic } });
    defer cat.deinit();
    try std.testing.expectEqual(0, try cat.resolve(&.{ l, v }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ l, v, t }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ l, v, archaic }, false));
}

test "a missing Hangul syllable cannot fall back to an LV and a detached final Jamo" {
    const letters = [_]u32{ 0x1100, 0x1161, 0x11a8 };
    var cat = try testCatalog(&.{ &.{ '가', 0x11a8, 0x302e }, &.{ letters[0], letters[1], letters[2], 0x302e }, &.{ '각', 0x302e } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ '각', 0x302e }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{'각'}, false));
    var missing = try testCatalog(&.{ &.{ '가', 0x11a8 }, &letters });
    defer missing.deinit();
    try std.testing.expectEqual(1, try missing.resolve(&.{'각'}, false));
}

test "variation selectors block accent decomposition but not Hangul preprocessing" {
    var cat = try testCatalog(&.{ &.{ 0x1100, 0x1161, 0x11a8, 0x301 }, &.{ '가', '각', 0x301, 0x341 } });
    defer cat.deinit();
    try std.testing.expectEqual(0, try cat.resolve(&.{ '각', 0xfe00, 0x301 }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ '가', 0x301, 0xe0100 }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ '가', 0x341, 0xe0100 }, false));
}

test "a synthesized space keeps its accents but a selector or visible Ogham space needs literal coverage" {
    var cat = try testCatalog(&.{ &.{ ' ', 0xa0, 0x1680, 0x2003 }, &.{0x30d}, &.{ ' ', 0x301, 0x30d }, &.{ 0x3000, 0x30d } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{ 0xa0, 0x30d }, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 0x2003, 0x341, 0x30d }, false));
    try std.testing.expectEqual(3, try cat.resolve(&.{ 0x3000, 0x30d }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 0xa0, 0x30d, 0xfe00 }, false));
    try std.testing.expectEqual(0, try cat.resolve(&.{ 0x1680, 0x30d }, false));
}

test "non-breaking hyphens can use a fallback hyphen without losing attached marks" {
    var cat = try testCatalog(&.{ &.{'-'}, &.{0x2010}, &.{ 0x2010, 0x301 }, &.{ 0x2011, 0x301 } });
    defer cat.deinit();
    try std.testing.expectEqual(3, try cat.resolve(&.{0x2011}, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 0x2011, 0x301 }, false));
    try std.testing.expectEqual(3, try cat.resolve(&.{ 0x2011, 0x301, 0xfe00 }, false));
    var missing = try testCatalog(&.{ &.{'-'}, &.{0x2010}, &.{ 0x2010, 0x301 } });
    defer missing.deinit();
    try std.testing.expectEqual(1, try missing.resolve(&.{0x2011}, false));
    try std.testing.expectEqual(2, try missing.resolve(&.{ 0x2011, 0x301 }, false));
}

test "a missing precomposed character falls back to a complete canonical decomposition" {
    var cat = try testCatalog(&.{ &.{'a'}, &.{ 'a', 0x302, 0x301 }, &.{ 'â', 0x301, 0x30d } });
    defer cat.deinit();
    try std.testing.expectEqual(1, try cat.resolve(&.{'ấ'}, false));
    try std.testing.expectEqual(2, try cat.resolve(&.{ 'ấ', 0x30d }, false));
    try std.testing.expectEqual(1, try cat.resolve(&.{ 'ấ', 0x30e }, false));
}

pub const Metrics = struct { cw: u16, ch: u16, baseline: i16 };
pub const load_flags: c.FT_Int32 = c.FT_LOAD_COLOR | c.FT_LOAD_NO_SVG;

// Programming fonts often implement operators as contextual alternates
// (calt). Leave required substitutions such as rlig, rclt and ccmp intact.
const no_ligatures = blk: {
    const tags = [_]*const [4]u8{ "liga", "clig", "dlig", "calt" };
    var features: [tags.len]c.hb_feature_t = undefined;
    for (&features, tags) |*feature, tag| feature.* = .{
        .tag = std.mem.readInt(u32, tag, .big),
        .value = 0,
        .start = c.HB_FEATURE_GLOBAL_START,
        .end = c.HB_FEATURE_GLOBAL_END,
    };
    break :blk features;
};

pub fn ligatureFeatures(enabled: bool) []const c.hb_feature_t {
    return if (enabled) &.{} else &no_ligatures;
}

pub const Face = struct {
    source: *const Source,
    px: u16,
    ft: c.FT_Face,
    hb: ?*c.hb_font_t = null,
    latin: [2]?*c.hb_shape_plan_t = @splat(null),
    // A Japanese line can switch between Han and both kana scripts
    // every few glyphs, all in one face. Keep the hot plans together.
    other: [3]?struct { script: c.hb_script_t, ligatures: bool, plan: *c.hb_shape_plan_t } = @splat(null),
    next_plan: u8 = 0,
    scale: f64,
    strike_ppem: c_long = 0,
    rendered: ?struct { glyph: u32, synthetic: u2, advance: c_long } = null,
    used: u64 = 0,

    fn init(lib: c.FT_Library, source: *const Source, px: u16) !Face {
        var ft: c.FT_Face = null;
        if (c.FT_New_Face(lib, source.file, source.index, &ft) != 0) return error.OpenFont;
        errdefer _ = c.FT_Done_Face(ft);
        if (c.FT_Select_Charmap(ft, c.FT_ENCODING_UNICODE) != 0) return error.FontCharmap;
        var face: Face = .{ .source = source, .px = px, .ft = ft, .scale = 1 };
        if (ft.*.face_flags & c.FT_FACE_FLAG_SCALABLE != 0) {
            if (c.FT_Set_Pixel_Sizes(ft, 0, px) != 0) return error.FontSize;
        } else {
            if (ft.*.num_fixed_sizes <= 0) return error.FontSize;
            const best = face.strike(px);
            face.strike_ppem = ft.*.available_sizes[best].y_ppem;
            if (face.strike_ppem <= 0 or c.FT_Select_Size(ft, @intCast(best)) != 0) return error.FontSize;
            face.scaleStrike(px);
        }
        return face;
    }

    fn strike(self: *const Face, px: u16) usize {
        const strikes = self.ft.*.available_sizes[0..@intCast(self.ft.*.num_fixed_sizes)];
        const goal = @as(c_long, px) * 64;
        var best: usize = 0;
        for (strikes[1..], 1..) |s, i| {
            if (@abs(s.y_ppem - goal) < @abs(strikes[best].y_ppem - goal)) best = i;
        }
        return best;
    }

    fn scaleStrike(self: *Face, px: u16) void {
        self.px = px;
        self.scale = @as(f64, @floatFromInt(px)) * 64 / @as(f64, @floatFromInt(self.strike_ppem));
    }

    fn matches(self: *Face, source: *const Source, px: u16) bool {
        // Style catalogs may reference the same Fontconfig file and named
        // instance. Synthetic styles apply to a loaded glyph, not its face.
        if (self.px != px and self.strike_ppem == 0) return false;
        if (!self.source.sameFace(source)) return false;
        if (self.px == px) return true;
        // A bitmap font (notably color emoji) can use one strike at every
        // zoom level. Keep its native FT size, HB caches and decoded slot;
        // only the conversion to terminal pixels depends on the request.
        if (self.ft.*.available_sizes[self.strike(px)].y_ppem != self.strike_ppem) return false;
        self.scaleStrike(px);
        return true;
    }

    fn deinit(self: *Face) void {
        for (self.latin) |slot| if (slot) |plan| c.hb_shape_plan_destroy(plan);
        for (self.other) |slot| if (slot) |other| c.hb_shape_plan_destroy(other.plan);
        if (self.hb) |hb| c.hb_font_destroy(hb);
        _ = c.FT_Done_Face(self.ft);
    }

    pub fn shaper(self: *Face) !*c.hb_font_t {
        // HarfBuzz is free to replace the FT glyph slot while shaping.
        self.rendered = null;
        if (self.hb) |hb| return hb;
        const hb = c.hb_ft_font_create_referenced(self.ft) orelse return error.OutOfMemory;
        if (hb == c.hb_font_get_empty()) return error.OutOfMemory;
        // Don't decode PNG strikes on the render thread just for advances.
        c.hb_ft_font_set_load_flags(hb, load_flags | c.FT_LOAD_BITMAP_METRICS_ONLY);
        self.hb = hb;
        return hb;
    }

    // The font and its normalized variation coordinates are fixed for this face.
    pub fn shapePlan(self: *Face, props: *const c.hb_segment_properties_t, ligatures: bool) !*c.hb_shape_plan_t {
        if (props.script == c.HB_SCRIPT_LATIN) {
            if (self.latin[@intFromBool(ligatures)]) |plan| return plan;
        } else for (self.other) |slot| {
            const other = slot orelse break;
            if (other.script == props.script and other.ligatures == ligatures) return other.plan;
        }
        const hb = self.hb.?;
        var n: c_uint = 0;
        const coords = c.hb_font_get_var_coords_normalized(hb, &n);
        // The slots above own the plans. HarfBuzz's cached variant would
        // also retain every displaced script until face teardown.
        const features = ligatureFeatures(ligatures);
        const plan = c.hb_shape_plan_create2(c.hb_font_get_face(hb), props, features.ptr, @intCast(features.len), coords, n, null) orelse return error.OutOfMemory;
        if (plan == c.hb_shape_plan_get_empty()) return error.ShapeText;
        if (props.script == c.HB_SCRIPT_LATIN) {
            self.latin[@intFromBool(ligatures)] = plan;
        } else {
            const slot = &self.other[self.next_plan];
            if (slot.*) |old| c.hb_shape_plan_destroy(old.plan);
            slot.* = .{ .script = props.script, .ligatures = ligatures, .plan = plan };
            self.next_plan = @intCast((self.next_plan + 1) % self.other.len);
        }
        return plan;
    }

    pub fn metrics(self: *Face) !Metrics {
        self.rendered = null;
        if (c.FT_Load_Char(self.ft, 'M', load_flags | c.FT_LOAD_BITMAP_METRICS_ONLY) != 0) return error.FontMetrics;
        const m = self.ft.*.size.*.metrics;
        const unit = self.scale / 64;
        const asc = @ceil(@as(f64, @floatFromInt(m.ascender)) * unit);
        const desc = @ceil(@as(f64, @floatFromInt(-m.descender)) * unit);
        const line = @round(@as(f64, @floatFromInt(m.height)) * unit);
        // Respect the face's own line spacing and leave one extra pixel at
        // 16px for separation, centered around the ascent and descent.
        const height = @max(line, asc + desc) + @round(@as(f64, @floatFromInt(self.px)) / 16);
        const advance = @round(@as(f64, @floatFromInt(self.ft.*.glyph.*.advance.x)) * unit);
        if (advance > 32767 or height < 1 or height > 32767 or asc < 0 or desc < 0) return error.FontMetrics;
        return .{
            .cw = @intFromFloat(@max(1, advance)),
            .ch = @intFromFloat(height),
            .baseline = @intFromFloat(asc + @floor((height - asc - desc) / 2)),
        };
    }
};

test "style aliases reuse a native face without confusing sizes" {
    var cat = try Catalog.init(0);
    defer cat.deinit();
    var faces = try Faces.init();
    defer faces.deinit();
    var other = cat.sources[0];
    // Fontconfig patterns need not intern equivalent filenames.
    const copy = try std.testing.allocator.dupeSentinel(u8, std.mem.span(other.file), 0);
    defer std.testing.allocator.free(copy);
    other.file = copy.ptr;
    const regular = try faces.get(&cat.sources[0], 16);
    const shaper = try regular.shaper();
    const grid = try regular.metrics();
    const aliased = try faces.get(&other, 16);
    try std.testing.expectEqual(shaper, try aliased.shaper());
    _ = try (try faces.get(&other, 24)).metrics();
    try std.testing.expectEqualDeep(grid, try (try faces.get(&cat.sources[0], 16)).metrics());
}

/// Each thread has a private FreeType library and sized-face LRU. Never
/// mutate a face's size while a HarfBuzz font or a glyph slot refers to it.
pub const Faces = struct {
    pub const capacity = 24;

    lib: c.FT_Library,
    slots: [capacity]Face = undefined,
    len: usize = 0,
    clock: u64 = 0,
    recent: usize = 0,
    previous: usize = 0,

    pub fn init() !Faces {
        var lib: c.FT_Library = null;
        if (c.FT_Init_FreeType(&lib) != 0) return error.FreeTypeInit;
        return .{ .lib = lib };
    }

    pub fn deinit(self: *Faces) void {
        for (self.slots[0..self.len]) |*slot| slot.deinit();
        _ = c.FT_Done_FreeType(self.lib);
    }

    pub fn get(self: *Faces, source: *const Source, px: u16) !*Face {
        if (px == 0) return error.FontSize;
        if (self.len != 0) {
            const recent = &self.slots[self.recent];
            // Mixed scripts often alternate between two sources. Check
            // identity before comparing any filenames across catalogs.
            const prev = &self.slots[self.previous];
            if (prev.source == source and prev.px == px and self.previous != self.recent) {
                self.clock += 1;
                prev.used = self.clock;
                std.mem.swap(usize, &self.recent, &self.previous);
                return prev;
            }
            if (recent.matches(source, px)) return recent;
        }
        self.clock += 1;
        var victim: usize = 0;
        for (self.slots[0..self.len], 0..) |*slot, i| {
            if (i != self.recent and slot.matches(source, px)) {
                self.previous = self.recent;
                self.recent = i;
                slot.used = self.clock;
                return slot;
            }
            if (slot.used < self.slots[victim].used) victim = i;
        }
        const face = try Face.init(self.lib, source, px);
        if (self.len < self.slots.len) {
            victim = self.len;
            self.len += 1;
        } else self.slots[victim].deinit();
        self.previous = self.recent;
        self.recent = victim;
        self.slots[victim] = face;
        self.slots[victim].used = self.clock;
        return &self.slots[victim];
    }
};
