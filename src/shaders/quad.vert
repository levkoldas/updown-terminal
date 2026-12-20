#version 460
#extension GL_EXT_buffer_reference : require

// Identical to the host's 16-byte Quad: xy, wh, packed texture, rgba.
layout(buffer_reference, std430, buffer_reference_align = 16) readonly buffer Geometry {
    uvec4 quads[];
};

// One level of indirection batches unrelated retained allocations in painter's
// order. Only this small table changes when output shifts an older block.
struct Segment {
    Geometry geometry;
    int rowY;
    uint count;
};
layout(buffer_reference, std430, buffer_reference_align = 8) readonly buffer Segments {
    Segment entries[];
};
layout(push_constant) uniform View {
    Segments segments;
    vec2 pixelScale;
} view;

layout(location = 0) noperspective out vec2 uv;
layout(location = 1) flat out vec4 color;
layout(location = 2) flat out uint kind;

void main() {
    // firstVertex is a multiple of four. Its high bits select the smallest
    // power-of-two stride that holds this draw's widest segment.
    uint shift = uint(gl_VertexIndex) >> 2;
    uint lane = uint(gl_InstanceIndex) & ((1u << shift) - 1u);
    Segment segment = view.segments.entries[uint(gl_InstanceIndex) >> shift];
    if (lane >= segment.count) {
        gl_Position = vec4(-2.0, -2.0, 0.0, 1.0);
        return;
    }

    uvec4 q = segment.geometry.quads[lane];
    ivec2 origin = ivec2(bitfieldExtract(int(q.x), 0, 16),
                         bitfieldExtract(int(q.x), 16, 16) + segment.rowY);
    vec2 size = vec2(q.y & 65535u, q.y >> 16);
    vec2 corner = vec2(gl_VertexIndex & 1, (gl_VertexIndex >> 1) & 1);
    vec2 offset = size * corner;
    gl_Position = vec4((vec2(origin) + offset) * view.pixelScale - 1.0, 0.0, 1.0);
    uv = vec2(bitfieldExtract(q.z, 0, 11), bitfieldExtract(q.z, 11, 11)) + offset;
    color = unpackUnorm4x8(q.w);
    kind = q.z >> 22;
    // Premultiply the solid/mask tint once per vertex. Color glyphs only
    // consume color.a, so they need no separate vertex path.
    color.rgb *= color.a;
}
