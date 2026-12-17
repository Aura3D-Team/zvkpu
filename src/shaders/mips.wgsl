// Halves one mip level into the next: WebGPU has no blit. One triangle covers the whole target.

@group(0) @binding(0) var source: texture_2d<f32>;
@group(0) @binding(1) var linear: sampler;

struct Corner { @builtin(position) position: vec4f, @location(0) uv: vec2f }

@vertex
fn vs_main(@builtin(vertex_index) index: u32) -> Corner {
    let uv = vec2f(f32((index << 1) & 2), f32(index & 2));
    return Corner(vec4f(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1), uv);
}

@fragment
fn fs_main(corner: Corner) -> @location(0) vec4f {
    return textureSampleLevel(source, linear, corner.uv, 0);
}
