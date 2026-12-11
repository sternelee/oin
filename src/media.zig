//! Media and binary attachments in the conversation: magic-byte sniffing,
//! size limits, text vs. binary classification, and the canonical content
//! blocks every wire adapter converts:
//!
//!   * image:    {"type":"image","source":{"type":"base64","media_type":"image/png","data":"..."}}
//!   * document: {"type":"document","source":{"type":"base64","media_type":"application/pdf","data":"..."},"title":"..."}
//!   * audio:    {"type":"audio","source":{"type":"base64","media_type":"audio/wav","data":"..."},"title":"..."}
//!
//! User messages carry media blocks directly; tool results carry images in
//! `images` and non-image media (PDF, audio) in `attachments` ({media_type,
//! data, name?}). Any other binary file travels as a lightweight
//! `<attached-file ... binary="true" />` text reference so the agent can
//! inspect it with tools without breaking wire APIs.
//!
//! Models or APIs that do not accept a modality get a text placeholder
//! instead (`filterMedia`), so a session can switch models freely.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");

/// The largest image accepted (decoded bytes): the strictest provider limit.
pub const max_bytes = 5 * 1024 * 1024;
/// The largest PDF or audio attachment inlined in a prompt (decoded bytes):
/// fits Gemini inline (20 MB), OpenAI (25-32 MB) and Anthropic (32 MB).
pub const max_file_bytes = 20 * 1024 * 1024;
/// The largest raw upload materialized to disk (matches HTTP POST /upload).
pub const max_upload_bytes = 32 * 1024 * 1024;
/// The largest image side in pixels accepted by every provider.
pub const max_side = 8000;

pub const Kind = enum {
    image,
    document,
    audio,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .image => "image",
            .document => "pdf",
            .audio => "audio",
        };
    }
};

pub const AudioSupport = enum {
    none,
    /// OpenAI Chat Completions: WAV and MP3 only.
    wav_mp3,
    /// Gemini inlineData: all supported audio formats.
    all,
};

pub const Caps = struct {
    images: bool = false,
    pdf: bool = false,
    audio: AudioSupport = .none,
};

pub const Format = enum {
    png,
    jpeg,
    gif,
    webp,
    pdf,
    wav,
    mp3,
    ogg,
    flac,
    m4a,
    aac,
    aiff,

    pub fn kind(f: Format) Kind {
        return switch (f) {
            .png, .jpeg, .gif, .webp => .image,
            .pdf => .document,
            .wav, .mp3, .ogg, .flac, .m4a, .aac, .aiff => .audio,
        };
    }

    pub fn mediaType(f: Format) []const u8 {
        return switch (f) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
            .pdf => "application/pdf",
            .wav => "audio/wav",
            .mp3 => "audio/mpeg",
            .ogg => "audio/ogg",
            .flac => "audio/flac",
            .m4a => "audio/mp4",
            .aac => "audio/aac",
            .aiff => "audio/aiff",
        };
    }

    /// OpenAI Chat Completions `input_audio.format`, or null when unsupported there.
    pub fn openaiAudioFormat(f: Format) ?[]const u8 {
        return switch (f) {
            .wav => "wav",
            .mp3 => "mp3",
            else => null,
        };
    }

    pub fn fromMediaType(mt_in: []const u8) ?Format {
        const mt = essence(mt_in);
        const pairs = .{
            .{ "image/png", Format.png },
            .{ "image/jpeg", Format.jpeg },
            .{ "image/jpg", Format.jpeg },
            .{ "image/gif", Format.gif },
            .{ "image/webp", Format.webp },
            .{ "application/pdf", Format.pdf },
            .{ "audio/wav", Format.wav },
            .{ "audio/x-wav", Format.wav },
            .{ "audio/wave", Format.wav },
            .{ "audio/mpeg", Format.mp3 },
            .{ "audio/mp3", Format.mp3 },
            .{ "audio/ogg", Format.ogg },
            .{ "audio/opus", Format.ogg },
            .{ "audio/flac", Format.flac },
            .{ "audio/x-flac", Format.flac },
            .{ "audio/mp4", Format.m4a },
            .{ "audio/m4a", Format.m4a },
            .{ "audio/x-m4a", Format.m4a },
            .{ "audio/aac", Format.aac },
            .{ "audio/aiff", Format.aiff },
            .{ "audio/x-aiff", Format.aiff },
        };
        inline for (pairs) |p| {
            if (std.ascii.eqlIgnoreCase(mt, p[0])) return p[1];
        }
        return null;
    }

    pub fn fromImageMediaType(mt: []const u8) ?Format {
        const f = fromMediaType(mt) orelse return null;
        return if (f.kind() == .image) f else null;
    }

    pub fn fromAudioMediaType(mt: []const u8) ?Format {
        const f = fromMediaType(mt) orelse return null;
        return if (f.kind() == .audio) f else null;
    }
};

/// The bare MIME type without parameters ("application/pdf; name=a.pdf" -> "application/pdf").
pub fn essence(mt: []const u8) []const u8 {
    const bare = if (std.mem.findScalar(u8, mt, ';')) |i| mt[0..i] else mt;
    return util.trimSpace(bare);
}

/// The media format by magic bytes (image, PDF or audio), or null when `data`
/// is not a natively supported media format.
pub fn sniff(data: []const u8) ?Format {
    const s = std.mem.startsWith;
    if (s(u8, data, "\x89PNG\r\n\x1a\n")) return .png;
    if (s(u8, data, "\xff\xd8\xff")) return .jpeg;
    if (s(u8, data, "GIF87a") or s(u8, data, "GIF89a")) return .gif;
    if (data.len >= 12 and s(u8, data, "RIFF")) {
        if (std.mem.eql(u8, data[8..12], "WEBP")) return .webp;
        if (std.mem.eql(u8, data[8..12], "WAVE")) return .wav;
    }
    if (data.len >= 12 and s(u8, data, "FORM")) {
        if (std.mem.eql(u8, data[8..12], "AIFF") or std.mem.eql(u8, data[8..12], "AIFC")) return .aiff;
    }
    if (s(u8, data, "%PDF-")) return .pdf;
    // Some PDFs carry a UTF-8 BOM or short whitespace preamble before %PDF-
    if (data.len >= 8) {
        const head = data[0..@min(data.len, 1024)];
        if (std.mem.find(u8, head, "%PDF-")) |pos| {
            if (pos > 0 and isPdfPreamble(head[0..pos]) and !isText(data)) return .pdf;
        }
    }
    if (s(u8, data, "fLaC")) return .flac;
    if (s(u8, data, "OggS\x00")) {
        // Ogg Theora is video, not audio
        if (data.len >= 35 and std.mem.eql(u8, data[28..35], "\x80theora")) return null;
        return .ogg;
    }
    // ID3v2 tag ("ID3" + major version 2..4)
    if (data.len >= 4 and s(u8, data, "ID3") and data[3] >= 2 and data[3] <= 4) return .mp3;
    if (data.len >= 3 and data[0] == 0xff) {
        // AAC ADTS: 12-bit sync and layer bits 00
        if ((data[1] & 0xf6) == 0xf0) return .aac;
        // MPEG audio Layer II or III frame (Layer I excluded: matches UTF-16LE BOM)
        const layer = (data[1] >> 1) & 0x03;
        if ((data[1] & 0xe0) == 0xe0 and ((data[1] >> 3) & 0x03) != 1 and (layer == 1 or layer == 2) and
            (data[2] >> 4) != 0x0f and ((data[2] >> 2) & 0x03) != 0x03)
        {
            return .mp3;
        }
    }
    // ISO-BMFF container: M4A/M4B audio
    if (data.len >= 12 and std.mem.eql(u8, data[4..8], "ftyp")) {
        const brand = data[8..12];
        if (std.mem.eql(u8, brand, "M4A ") or std.mem.eql(u8, brand, "M4B ")) return .m4a;
        const box_size = std.mem.readInt(u32, data[0..4], .big);
        const box_end = @min(@as(usize, box_size), data.len);
        if (box_end >= 20 and !std.mem.eql(u8, brand, "qt  ") and !std.mem.eql(u8, brand, "avif") and !std.mem.eql(u8, brand, "heic")) {
            var off: usize = 16;
            while (off + 4 <= box_end) : (off += 4) {
                if (std.mem.eql(u8, data[off .. off + 4], "M4A ") or std.mem.eql(u8, data[off .. off + 4], "M4B ")) return .m4a;
            }
        }
    }
    return null;
}

fn isPdfPreamble(prefix: []const u8) bool {
    var s = prefix;
    if (std.mem.startsWith(u8, s, "\xef\xbb\xbf")) s = s[3..];
    for (s) |b| if (!std.ascii.isWhitespace(b)) return false;
    return true;
}

/// The image format by magic bytes, or null when `data` is not a supported image.
pub fn sniffImage(data: []const u8) ?Format {
    const f = sniff(data) orelse return null;
    return if (f.kind() == .image) f else null;
}

/// True when `bytes` looks like UTF-8 text (no NUL bytes, valid UTF-8, and
/// few control characters in the leading 8 KB sample).
pub fn isText(bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    const sample_len = @min(bytes.len, 8192);
    const sample = bytes[0..sample_len];
    if (std.mem.findScalar(u8, sample, 0) != null) return false;
    // Trim an incomplete UTF-8 sequence at the 8 KB sample boundary.
    var check = sample;
    if (bytes.len > sample_len) {
        var cut = sample_len;
        var back: usize = 0;
        while (cut > 0 and back < 4 and util.isContinuation(sample[cut - 1])) : (back += 1) cut -= 1;
        if (cut > 0 and sample[cut - 1] >= 0xc0) {
            const lead = sample[cut - 1];
            const need: usize = if (lead >= 0xf0) 4 else if (lead >= 0xe0) 3 else 2;
            if (sample_len - (cut - 1) < need) check = sample[0 .. cut - 1];
        }
    }
    if (!std.unicode.utf8ValidateSlice(check)) return false;
    var controls: usize = 0;
    for (check) |b| {
        if (b < 9 or (b > 13 and b < 32)) controls += 1;
    }
    return controls * 10 <= check.len * 3;
}

/// True for file names that look like images (by extension).
pub fn hasImageExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    inline for (.{ ".png", ".jpg", ".jpeg", ".gif", ".webp" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

/// Best-effort MIME type from a file's extension.
pub fn mimeFromPath(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const pairs = .{
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".webp", "image/webp" },
        .{ ".svg", "image/svg+xml" },
        .{ ".bmp", "image/bmp" },
        .{ ".ico", "image/x-icon" },
        .{ ".avif", "image/avif" },
        .{ ".heic", "image/heic" },
        .{ ".pdf", "application/pdf" },
        .{ ".wav", "audio/wav" },
        .{ ".mp3", "audio/mpeg" },
        .{ ".ogg", "audio/ogg" },
        .{ ".opus", "audio/ogg" },
        .{ ".flac", "audio/flac" },
        .{ ".m4a", "audio/mp4" },
        .{ ".aac", "audio/aac" },
        .{ ".aif", "audio/aiff" },
        .{ ".aiff", "audio/aiff" },
        .{ ".mp4", "video/mp4" },
        .{ ".mov", "video/quicktime" },
        .{ ".webm", "video/webm" },
        .{ ".mkv", "video/x-matroska" },
        .{ ".avi", "video/x-msvideo" },
        .{ ".zip", "application/zip" },
        .{ ".gz", "application/gzip" },
        .{ ".tar", "application/x-tar" },
        .{ ".7z", "application/x-7z-compressed" },
        .{ ".docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document" },
        .{ ".xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" },
        .{ ".pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation" },
        .{ ".csv", "text/csv" },
        .{ ".json", "application/json" },
        .{ ".xml", "application/xml" },
        .{ ".html", "text/html" },
        .{ ".htm", "text/html" },
        .{ ".md", "text/markdown" },
        .{ ".txt", "text/plain" },
        .{ ".sqlite", "application/vnd.sqlite3" },
        .{ ".db", "application/vnd.sqlite3" },
        .{ ".wasm", "application/wasm" },
        .{ ".parquet", "application/vnd.apache.parquet" },
    };
    inline for (pairs) |p| {
        if (std.ascii.eqlIgnoreCase(ext, p[0])) return p[1];
    }
    return "application/octet-stream";
}

pub const Size = struct { width: u32, height: u32 };

/// Pixel dimensions from the image header, when they can be read.
pub fn dimensions(f: Format, d: []const u8) ?Size {
    const be16 = struct {
        fn read(b: []const u8) u32 {
            return @as(u32, b[0]) << 8 | b[1];
        }
    }.read;
    const be32 = std.mem.readInt;
    switch (f) {
        .png => {
            if (d.len < 24) return null;
            return .{ .width = be32(u32, d[16..20], .big), .height = be32(u32, d[20..24], .big) };
        },
        .gif => {
            if (d.len < 10) return null;
            return .{ .width = std.mem.readInt(u16, d[6..8], .little), .height = std.mem.readInt(u16, d[8..10], .little) };
        },
        .jpeg => {
            // walk the marker segments to the first start-of-frame
            var i: usize = 2;
            while (i + 4 <= d.len) {
                if (d[i] != 0xff) return null;
                const marker = d[i + 1];
                if (marker == 0xff) {
                    i += 1;
                    continue;
                }
                if (marker == 0xd8 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
                    i += 2;
                    continue;
                }
                const len = be16(d[i + 2 .. i + 4]);
                const sof = marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc;
                if (sof) {
                    if (i + 9 > d.len) return null;
                    return .{ .height = be16(d[i + 5 .. i + 7]), .width = be16(d[i + 7 .. i + 9]) };
                }
                if (len < 2) return null;
                i += 2 + len;
            }
            return null;
        },
        .webp => {
            if (d.len < 30) return null;
            const chunk = d[12..16];
            if (std.mem.eql(u8, chunk, "VP8X")) {
                const w = 1 + (@as(u32, d[24]) | @as(u32, d[25]) << 8 | @as(u32, d[26]) << 16);
                const h = 1 + (@as(u32, d[27]) | @as(u32, d[28]) << 8 | @as(u32, d[29]) << 16);
                return .{ .width = w, .height = h };
            }
            if (std.mem.eql(u8, chunk, "VP8 ")) {
                return .{ .width = std.mem.readInt(u16, d[26..28], .little) & 0x3fff, .height = std.mem.readInt(u16, d[28..30], .little) & 0x3fff };
            }
            if (std.mem.eql(u8, chunk, "VP8L")) {
                const b = d[21..25];
                const w = 1 + (@as(u32, b[0]) | (@as(u32, b[1] & 0x3f) << 8));
                const h = 1 + ((@as(u32, b[1]) >> 6) | (@as(u32, b[2]) << 2) | (@as(u32, b[3] & 0x0f) << 10));
                return .{ .width = w, .height = h };
            }
            return null;
        },
        else => return null,
    }
}

pub const Attachment = struct {
    media_type: []const u8,
    /// Base64.
    data: []const u8,
    /// Optional filename or relative path (for documents, audio, placeholders).
    name: []const u8 = "",

    pub fn format(self: Attachment) ?Format {
        return Format.fromMediaType(self.media_type);
    }

    pub fn kind(self: Attachment) Kind {
        if (self.format()) |f| return f.kind();
        if (std.mem.startsWith(u8, self.media_type, "audio/")) return .audio;
        if (std.mem.eql(u8, essence(self.media_type), "application/pdf")) return .document;
        return .image;
    }
};

/// Backwards-compatible alias for `Attachment`.
pub const Image = Attachment;

pub const LoadError = error{ OutOfMemory, NotAnImage, NotAudio, NotMedia, TooLarge, FileTooLarge, TooManyPixels };

/// Validates raw image bytes and encodes them (in `a`).
pub fn fromBytes(a: Allocator, bytes: []const u8) LoadError!Image {
    const f = sniffImage(bytes) orelse return error.NotAnImage;
    if (bytes.len > max_bytes) return error.TooLarge;
    if (dimensions(f, bytes)) |sz| {
        if (sz.width > max_side or sz.height > max_side) return error.TooManyPixels;
    }
    return .{ .media_type = f.mediaType(), .data = try encodeBase64(a, bytes) };
}

/// Validates raw media bytes (image, PDF or audio) and encodes them (in `a`).
pub fn mediaFromBytes(a: Allocator, bytes: []const u8, name: []const u8) LoadError!Attachment {
    const f = sniff(bytes) orelse return error.NotMedia;
    switch (f.kind()) {
        .image => {
            if (bytes.len > max_bytes) return error.TooLarge;
            if (dimensions(f, bytes)) |sz| {
                if (sz.width > max_side or sz.height > max_side) return error.TooManyPixels;
            }
        },
        .document, .audio => {
            if (bytes.len > max_file_bytes) return error.FileTooLarge;
        },
    }
    return .{ .media_type = f.mediaType(), .data = try encodeBase64(a, bytes), .name = name };
}

/// A message for `fromBytes` / `mediaFromBytes` errors.
pub fn describeError(e: LoadError) []const u8 {
    return switch (e) {
        error.OutOfMemory => "out of memory",
        error.NotAnImage => "not a PNG, JPEG, GIF or WebP image",
        error.NotAudio => "not a WAV, MP3, OGG, FLAC, M4A, AAC or AIFF audio file",
        error.NotMedia => "not a supported image, PDF or audio file",
        error.TooLarge => "image is larger than 5 MB",
        error.FileTooLarge => "file is larger than 20 MB",
        error.TooManyPixels => "image is larger than 8000x8000 pixels",
    };
}

pub fn encodeBase64(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const enc = std.base64.standard.Encoder;
    const out = try a.alloc(u8, enc.calcSize(bytes.len));
    return enc.encode(out, bytes);
}

/// Decodes base64 (trimmed) up to `limit` decoded bytes.
pub fn decodeBase64(a: Allocator, b64_in: []const u8, limit: usize) error{ OutOfMemory, InvalidBase64, TooLarge }![]u8 {
    const b64 = std.mem.trim(u8, b64_in, " \t\r\n");
    if (decodedLen(b64) > limit) return error.TooLarge;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(b64) catch return error.InvalidBase64;
    if (n > limit) return error.TooLarge;
    const raw = try a.alloc(u8, n);
    errdefer a.free(raw);
    dec.decode(raw, b64) catch return error.InvalidBase64;
    return raw;
}

/// Decoded size of a base64 payload (for size checks without decoding).
pub fn decodedLen(b64: []const u8) usize {
    var n = b64.len / 4 * 3;
    if (std.mem.endsWith(u8, b64, "==")) n -|= 2 else if (std.mem.endsWith(u8, b64, "=")) n -|= 1;
    return n;
}

/// Validates an image given as base64 by a client (ACP, HTTP, plugins).
pub fn fromBase64(_: Allocator, media_type: []const u8, b64_in: []const u8) LoadError!Image {
    const b64 = std.mem.trim(u8, b64_in, " \t\r\n");
    const raw = decodeBase64(std.heap.c_allocator, b64, max_bytes) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        error.InvalidBase64 => error.NotAnImage,
    };
    defer std.heap.c_allocator.free(raw);
    const f = sniffImage(raw) orelse return error.NotAnImage;
    if (Format.fromMediaType(media_type)) |declared| {
        if (declared != f) return error.NotAnImage;
    }
    if (dimensions(f, raw)) |sz| {
        if (sz.width > max_side or sz.height > max_side) return error.TooManyPixels;
    }
    return .{ .media_type = f.mediaType(), .data = b64 };
}

/// Validates an audio clip given as base64 by a client (ACP, HTTP).
pub fn audioFromBase64(_: Allocator, media_type: []const u8, b64_in: []const u8, name: []const u8) LoadError!Attachment {
    const b64 = std.mem.trim(u8, b64_in, " \t\r\n");
    const raw = decodeBase64(std.heap.c_allocator, b64, max_file_bytes) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.FileTooLarge,
        error.InvalidBase64 => error.NotAudio,
    };
    defer std.heap.c_allocator.free(raw);
    const f = sniff(raw) orelse return error.NotAudio;
    if (f.kind() != .audio) return error.NotAudio;
    if (Format.fromMediaType(media_type)) |declared| {
        if (declared != f) return error.NotAudio;
    } else if (media_type.len > 0) {
        return error.NotAudio;
    }
    return .{ .media_type = f.mediaType(), .data = b64, .name = name };
}

/// The canonical content block for an image, PDF document or audio clip.
pub fn block(a: Allocator, att: Attachment) Allocator.Error!json.Value {
    const kind_name = switch (att.kind()) {
        .image => "image",
        .document => "document",
        .audio => "audio",
    };
    var o = try json.object(a, .{
        .type = kind_name,
        .source = .{ .type = "base64", .media_type = att.media_type, .data = att.data },
    });
    if (att.name.len > 0 and att.kind() != .image) {
        try o.object.put(a, "title", .{ .string = att.name });
    }
    return o;
}

/// A lightweight text block referencing a binary or oversized file on disk,
/// so the agent can inspect it with tools without pushing unsupported base64
/// over the wire.
pub fn binaryRefBlock(a: Allocator, path: []const u8, name: []const u8, media_type: []const u8, size: usize) Allocator.Error!json.Value {
    const mt = if (media_type.len > 0) media_type else mimeFromPath(if (name.len > 0) name else path);
    const show_name = name.len > 0 and !std.mem.eql(u8, util.basename(path), name);
    const text = if (show_name)
        try std.fmt.allocPrint(a, "<attached-file path=\"{s}\" name=\"{s}\" media_type=\"{s}\" bytes=\"{d}\" binary=\"true\" />", .{ path, name, mt, size })
    else
        try std.fmt.allocPrint(a, "<attached-file path=\"{s}\" media_type=\"{s}\" bytes=\"{d}\" binary=\"true\" />", .{ path, mt, size });
    return json.object(a, .{ .type = "text", .text = text });
}

/// {media_type, data, name?} as stored in a tool result's `images` or `attachments`.
pub fn toJson(a: Allocator, att: Attachment) Allocator.Error!json.Value {
    var o = try json.object(a, .{ .media_type = att.media_type, .data = att.data });
    if (att.name.len > 0) try o.object.put(a, "name", .{ .string = att.name });
    return o;
}

pub fn fromJson(v: json.Value) ?Attachment {
    const mt = json.str(v, "media_type");
    const data = json.str(v, "data");
    if (mt.len == 0 or data.len == 0) return null;
    return .{ .media_type = mt, .data = data, .name = json.str(v, "name") };
}

/// The attachment of a canonical image, document or audio block.
pub fn ofBlock(blk: json.Value) ?Attachment {
    const src = json.get(blk, "source") orelse return null;
    const mt = json.str(src, "media_type");
    const data = json.str(src, "data");
    if (mt.len == 0 or data.len == 0) return null;
    return .{ .media_type = mt, .data = data, .name = json.str(blk, "title") };
}

/// `data:` URL for APIs that take media as URLs.
pub fn dataUrl(a: Allocator, att: Attachment) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ att.media_type, att.data });
}

/// A filename safe to create under the uploads directory: last path segment,
/// no control characters or colons, not empty or a dot name, at most 200 bytes.
pub fn uploadName(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var base = raw;
    if (std.mem.findLastAny(u8, base, "/\\")) |i| base = base[i + 1 ..];
    var out: std.ArrayList(u8) = .empty;
    for (base) |c| if (c >= 0x20 and c != 0x7f and c != ':') try out.append(a, c);
    var n = std.mem.trim(u8, out.items, " .");
    if (n.len == 0) n = "file";
    return n[0..@min(n.len, 200)];
}

/// Saves bytes privately (mode 0600) under `<data_dir>/uploads/<hex>/<safe-name>`,
/// returning the saved path and sanitized filename.
pub fn saveUpload(a: Allocator, io: Io, data_dir: []const u8, raw_name: []const u8, data: []const u8) !struct { path: []const u8, name: []const u8 } {
    const name = try uploadName(a, raw_name);
    var id: [8]u8 = undefined;
    io.random(&id);
    const dir = try util.join(a, &.{ data_dir, "uploads", &std.fmt.bytesToHex(id, .lower) });
    const path = try util.join(a, &.{ dir, name });
    try writePrivate(io, dir, path, data);
    return .{ .path = path, .name = name };
}

fn writePrivate(io: Io, dir: []const u8, path: []const u8, data: []const u8) !void {
    const perms: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
    const cwd = Io.Dir.cwd();
    if (dir.len > 0) try cwd.createDirPath(io, dir);
    var f = try cwd.createFile(io, path, .{ .permissions = perms });
    defer f.close(io);
    if (builtin.os.tag != .windows) f.setPermissions(io, perms) catch {};
    var buf: [4096]u8 = undefined;
    var w = f.writer(io, &buf);
    try w.interface.writeAll(data);
    try w.interface.flush();
}

pub const placeholder = "[image omitted: the current model does not accept images]";

pub fn supportsAttachment(att: Attachment, caps: Caps) bool {
    return switch (att.kind()) {
        .image => caps.images,
        .document => caps.pdf,
        .audio => switch (caps.audio) {
            .none => false,
            .all => true,
            .wav_mp3 => if (att.format()) |f| f.openaiAudioFormat() != null else false,
        },
    };
}

fn placeholderFor(a: Allocator, att: Attachment, caps: Caps) Allocator.Error![]const u8 {
    return switch (att.kind()) {
        .image => placeholder,
        .document => if (att.name.len > 0)
            std.fmt.allocPrint(a, "[PDF \"{s}\" omitted: the current model does not accept PDFs]", .{att.name})
        else
            "[PDF omitted: the current model does not accept PDFs]",
        .audio => if (caps.audio == .wav_mp3) (if (att.name.len > 0)
            std.fmt.allocPrint(a, "[audio \"{s}\" ({s}) omitted: this API only accepts WAV and MP3 audio]", .{ att.name, att.media_type })
        else
            std.fmt.allocPrint(a, "[audio ({s}) omitted: this API only accepts WAV and MP3 audio]", .{att.media_type})) else (if (att.name.len > 0)
            std.fmt.allocPrint(a, "[audio \"{s}\" omitted: the current model does not accept audio]", .{att.name})
        else
            "[audio omitted: the current model does not accept audio]"),
    };
}

fn isMediaBlock(t: []const u8) bool {
    return std.mem.eql(u8, t, "image") or std.mem.eql(u8, t, "document") or std.mem.eql(u8, t, "audio");
}

/// True when any message carries an image (user block or tool-result image).
pub fn hasImages(msgs: json.Value) bool {
    for (json.items(msgs)) |m| for (json.arr(m, "content")) |b| {
        const t = json.str(b, "type");
        if (std.mem.eql(u8, t, "image")) return true;
        if (std.mem.eql(u8, t, "tool_result") and json.arr(b, "images").len > 0) return true;
    };
    return false;
}

/// True when any message carries media that `caps` does not accept.
pub fn needsFilter(msgs: json.Value, caps: Caps) bool {
    for (json.items(msgs)) |m| for (json.arr(m, "content")) |b| {
        const t = json.str(b, "type");
        if (isMediaBlock(t)) {
            if (ofBlock(b)) |att| if (!supportsAttachment(att, caps)) return true;
        } else if (std.mem.eql(u8, t, "tool_result")) {
            for (json.arr(b, "images")) |iv| if (fromJson(iv)) |att| if (!supportsAttachment(att, caps)) return true;
            for (json.arr(b, "attachments")) |av| if (fromJson(av)) |att| if (!supportsAttachment(att, caps)) return true;
        }
    };
    return false;
}

/// A copy of canonical messages with unsupported media blocks replaced by
/// clear text placeholders. Returns `msgs` itself when everything is
/// supported, so the request stays byte-identical.
pub fn filterMedia(a: Allocator, msgs: json.Value, caps: Caps) Allocator.Error!json.Value {
    if (!needsFilter(msgs, caps)) return msgs;
    var out = json.emptyArray(a);
    for (json.items(msgs)) |m| {
        var blocks = json.emptyArray(a);
        for (json.arr(m, "content")) |b| {
            const t = json.str(b, "type");
            if (isMediaBlock(t)) {
                if (ofBlock(b)) |att| if (!supportsAttachment(att, caps)) {
                    try json.push(&blocks, try json.object(a, .{ .type = "text", .text = try placeholderFor(a, att, caps) }));
                    continue;
                };
                try json.push(&blocks, b);
            } else if (std.mem.eql(u8, t, "tool_result")) {
                const imgs = json.arr(b, "images");
                const atts = json.arr(b, "attachments");
                if (imgs.len == 0 and atts.len == 0) {
                    try json.push(&blocks, b);
                    continue;
                }
                var kept_imgs = json.emptyArray(a);
                var kept_atts = json.emptyArray(a);
                var dropped_imgs: usize = 0;
                var notes: std.ArrayList(u8) = .empty;
                for (imgs) |iv| {
                    if (fromJson(iv)) |att| {
                        if (supportsAttachment(att, caps)) {
                            try json.push(&kept_imgs, iv);
                        } else dropped_imgs += 1;
                    }
                }
                for (atts) |av| {
                    if (fromJson(av)) |att| {
                        if (supportsAttachment(att, caps)) {
                            try json.push(&kept_atts, av);
                        } else {
                            try notes.print(a, "\n{s}", .{try placeholderFor(a, att, caps)});
                        }
                    }
                }
                if (dropped_imgs == 0 and notes.items.len == 0) {
                    try json.push(&blocks, b);
                    continue;
                }
                var copy = try json.shallowCopy(a, b);
                if (json.items(kept_imgs).len > 0) {
                    try copy.object.put(a, "images", kept_imgs);
                } else _ = copy.object.orderedRemove("images");
                if (json.items(kept_atts).len > 0) {
                    try copy.object.put(a, "attachments", kept_atts);
                } else _ = copy.object.orderedRemove("attachments");
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(a, json.str(b, "content"));
                if (dropped_imgs > 0) {
                    try text.print(a, "\n[{d} image{s} omitted: the current model does not accept images]", .{ dropped_imgs, if (dropped_imgs == 1) "" else "s" });
                }
                try text.appendSlice(a, notes.items);
                try copy.object.put(a, "content", .{ .string = text.items });
                try json.push(&blocks, copy);
            } else try json.push(&blocks, b);
        }
        var mm = try json.shallowCopy(a, m);
        try mm.object.put(a, "content", blocks);
        try json.push(&out, mm);
    }
    return out;
}

/// A copy of canonical messages with every image replaced by a text
/// placeholder (models without image input).
pub fn withoutImages(a: Allocator, msgs: json.Value) Allocator.Error!json.Value {
    return filterMedia(a, msgs, .{ .images = false, .pdf = true, .audio = .all });
}

const tiny_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x02\x00\x00\x00\x03\x08\x06\x00\x00\x00";
const tiny_pdf = "%PDF-1.4\n1 0 obj<<>>endobj\n%%EOF\n";
const tiny_wav = "RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00";

test sniff {
    try std.testing.expectEqual(Format.png, sniff(tiny_png).?);
    try std.testing.expectEqual(Size{ .width = 2, .height = 3 }, dimensions(.png, tiny_png).?);
    try std.testing.expect(sniff("hello") == null);
    try std.testing.expectEqual(Format.gif, sniff("GIF89a\x05\x00\x07\x00").?);
    try std.testing.expectEqual(Size{ .width = 5, .height = 7 }, dimensions(.gif, "GIF89a\x05\x00\x07\x00").?);
    // JPEG: SOI, APP0 (len 4), SOF0 with height 0x10, width 0x20
    const jpg = "\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\x00\x10\x00\x20\x03";
    try std.testing.expectEqual(Format.jpeg, sniff(jpg).?);
    try std.testing.expectEqual(Size{ .width = 32, .height = 16 }, dimensions(.jpeg, jpg).?);
    try std.testing.expect(hasImageExtension("a/b.PNG"));
    try std.testing.expect(!hasImageExtension("a/b.txt"));

    // PDF and audio sniffing
    try std.testing.expectEqual(Format.pdf, sniff(tiny_pdf).?);
    try std.testing.expectEqual(Format.wav, sniff(tiny_wav).?);
    try std.testing.expectEqual(Format.mp3, sniff("ID3\x03\x00\x00\x00\x00\x00\x00").?);
    try std.testing.expectEqual(Format.mp3, sniff("\xff\xfb\x90\x00").?);
    try std.testing.expectEqual(Format.ogg, sniff("OggS\x00\x02\x00\x00").?);
    try std.testing.expectEqual(Format.flac, sniff("fLaC\x00\x00\x00\x22").?);
    try std.testing.expectEqual(Format.m4a, sniff("\x00\x00\x00\x18ftypM4A \x00\x00\x00\x00").?);
    try std.testing.expectEqual(Format.aac, sniff("\xff\xf1\x50\x80").?);
    try std.testing.expectEqual(Format.aiff, sniff("FORM\x00\x00\x00\x10AIFF").?);
    try std.testing.expect(sniffImage(tiny_pdf) == null);
    try std.testing.expect(sniffImage(tiny_wav) == null);

    // Media type aliases and parameters
    try std.testing.expectEqual(Format.pdf, Format.fromMediaType("Application/PDF; name=a.pdf").?);
    try std.testing.expectEqual(Format.mp3, Format.fromMediaType("audio/mp3").?);
    try std.testing.expectEqual(Format.m4a, Format.fromMediaType("audio/m4a").?);
    try std.testing.expect(isText("hello\nworld\tutf8 café"));
    try std.testing.expect(!isText("abc\x00def"));
    try std.testing.expect(!isText("\xff\xfe\xfd"));
}

test filterMedia {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img = try fromBytes(a, tiny_png);
    const pdf = try mediaFromBytes(a, tiny_pdf, "spec.pdf");
    const wav = try mediaFromBytes(a, tiny_wav, "note.wav");
    const ogg = try mediaFromBytes(a, "OggS\x00\x02\x00\x00", "voice.ogg");

    try std.testing.expectEqualStrings("image/png", img.media_type);
    const again = try fromBase64(a, "image/png", img.data);
    try std.testing.expectEqualStrings(img.data, again.data);
    try std.testing.expectError(error.NotAnImage, fromBase64(a, "image/jpeg", img.data));
    try std.testing.expectError(error.NotAnImage, fromBase64(a, "application/pdf", pdf.data));
    const wav_again = try audioFromBase64(a, "audio/wav", wav.data, "note.wav");
    try std.testing.expectEqualStrings("audio/wav", wav_again.media_type);
    try std.testing.expectError(error.NotAudio, audioFromBase64(a, "audio/wav", img.data, ""));

    var content = json.emptyArray(a);
    try json.push(&content, try json.object(a, .{ .type = "text", .text = "look" }));
    try json.push(&content, try block(a, img));
    try json.push(&content, try block(a, pdf));
    try json.push(&content, try block(a, wav));
    try json.push(&content, try block(a, ogg));
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = content }));

    // Full support: byte-identical pointer returned
    const all_ok = try filterMedia(a, msgs, .{ .images = true, .pdf = true, .audio = .all });
    try std.testing.expectEqual(msgs, all_ok);

    // No images (legacy withoutImages)
    try std.testing.expect(hasImages(msgs));
    const no_img = try withoutImages(a, msgs);
    try std.testing.expect(!hasImages(no_img));
    try std.testing.expectEqualStrings(placeholder, json.str(json.arr(json.items(no_img)[0], "content")[1], "text"));

    // Chat Completions: wav ok, ogg omitted with format message
    const cc = try filterMedia(a, msgs, .{ .images = true, .pdf = true, .audio = .wav_mp3 });
    const cc_blocks = json.arr(json.items(cc)[0], "content");
    try std.testing.expectEqualStrings("audio", json.str(cc_blocks[3], "type"));
    try std.testing.expectEqualStrings("text", json.str(cc_blocks[4], "type"));
    try std.testing.expect(std.mem.find(u8, json.str(cc_blocks[4], "text"), "WAV and MP3") != null);

    // No PDF / no audio
    const none = try filterMedia(a, msgs, .{ .images = false, .pdf = false, .audio = .none });
    const nb = json.arr(json.items(none)[0], "content");
    try std.testing.expect(std.mem.find(u8, json.str(nb[2], "text"), "spec.pdf") != null);
    try std.testing.expect(std.mem.find(u8, json.str(nb[3], "text"), "note.wav") != null);
}
