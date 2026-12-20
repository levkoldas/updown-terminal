#version 460
#extension GL_EXT_samplerless_texture_functions : require

// Constant indices keep the two views independent of dynamic indexing features.
layout(binding = 0) uniform texture2DArray atlas[2];
layout(location = 0) noperspective in vec2 uv;
layout(location = 1) flat in vec4 color;
layout(location = 2) flat in uint kind;
layout(location = 0) out vec4 pixel;

void main() {
    // No interpolation between glyphs on adjacent texels or array layers.
    ivec3 address = ivec3(ivec2(uv), int(kind >> 2));
    if ((kind & 3u) == 1u) {
        pixel = color * texelFetch(atlas[0], address, 0).r;
    } else if ((kind & 3u) == 2u) {
        // FreeType color bitmaps arrive premultiplied; tint only their opacity.
        pixel = texelFetch(atlas[1], address, 0) * color.a;
    } else {
        pixel = color;
    }
}
